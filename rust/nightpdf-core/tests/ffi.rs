mod support;

use std::ffi::c_void;
use std::ptr;
use std::sync::Mutex;
use std::sync::atomic::{AtomicUsize, Ordering};

use nightpdf_core::*;
use support::pdf::{PageSpec, PdfBuilder, simple};
use support::*;

/// Bytes plus a count of how often Rust released them.
struct Owned {
    bytes: Vec<u8>,
    released: AtomicUsize,
}

unsafe extern "C" fn count_release(owner: *mut c_void) {
    unsafe { &*(owner as *const Owned) }.released.fetch_add(1, Ordering::SeqCst);
}

fn open_counted(owned: &Owned) -> (*mut npc_doc, i32) {
    let mut err = 12345;
    let doc = unsafe {
        npc_doc_open(
            owned.bytes.as_ptr(),
            owned.bytes.len(),
            owned as *const Owned as *mut c_void,
            Some(count_release),
            &mut err,
        )
    };
    (doc, err)
}

fn owned(bytes: Vec<u8>) -> Owned {
    Owned { bytes, released: AtomicUsize::new(0) }
}

#[test]
fn abi_version_and_struct_sizes() {
    assert_eq!(npc_abi_version(), 1);
    assert_eq!(npc_abi_version(), NPC_ABI_VERSION);
    use std::mem::size_of;
    assert_eq!(
        [
            size_of::<npc_page_info>(),
            size_of::<npc_dest>(),
            size_of::<npc_action>(),
            size_of::<npc_link>(),
            size_of::<npc_outline_item>(),
            size_of::<npc_tile>(),
            size_of::<npc_text_item>(),
            size_of::<npc_text_line>(),
            size_of::<npc_quad>(),
        ],
        [104, 16, 28, 52, 44, 40, 44, 24, 32]
    );
}

#[test]
fn bytes_are_released_exactly_once_on_every_path() {
    // Success: only after the document and its last worker are gone.
    let o = owned(sample());
    let (doc, err) = open_counted(&o);
    assert_eq!(err, NPC_OK);
    let mut e = 1;
    let worker = unsafe { npc_worker_new(doc, &mut e) };
    assert_eq!(e, NPC_OK);
    unsafe { npc_doc_free(doc) };
    assert_eq!(o.released.load(Ordering::SeqCst), 0);
    let (rc, _) = Worker(worker).render(tile(0, 0, 0.1, 0.0, 0.0, 8, 8)); // still renders; then dropped
    assert_eq!(rc, NPC_OK);
    assert_eq!(o.released.load(Ordering::SeqCst), 1);

    // Failure: before returning NULL.
    for (bytes, code) in [
        (b"not a pdf at all".to_vec(), NPC_ERR_INVALID_PDF),
        (fixture("enc-user-aes128.pdf"), NPC_ERR_PASSWORD),
    ] {
        let o = owned(bytes);
        let (doc, err) = open_counted(&o);
        assert!(doc.is_null());
        assert_eq!(err, code);
        assert_eq!(o.released.load(Ordering::SeqCst), 1);
    }

    // Empty and NULL input.
    let o = owned(Vec::new());
    let mut err = 0;
    let doc = unsafe { npc_doc_open(ptr::null(), 0, &o as *const Owned as *mut c_void, Some(count_release), &mut err) };
    assert!(doc.is_null());
    assert_eq!(err, NPC_ERR_ARGUMENT);
    assert_eq!(o.released.load(Ordering::SeqCst), 1);
    let o = owned(sample());
    let doc = unsafe { npc_doc_open(o.bytes.as_ptr(), 0, &o as *const Owned as *mut c_void, Some(count_release), &mut err) };
    assert!(doc.is_null());
    assert_eq!(err, NPC_ERR_ARGUMENT);
    assert_eq!(o.released.load(Ordering::SeqCst), 1);
    // A NULL err pointer is tolerated; no release function is fine too.
    let s = sample();
    let doc = unsafe { npc_doc_open(s.as_ptr(), s.len(), ptr::null_mut(), None, ptr::null_mut()) };
    assert!(!doc.is_null());
    unsafe { npc_doc_free(doc) };
}

#[test]
fn open_errors_and_permission_flags() {
    assert_eq!(open(b"%PDF-1.4\ngarbage".to_vec()).err(), Some(NPC_ERR_INVALID_PDF));
    assert_eq!(open(fixture("enc-user-aes128.pdf")).err(), Some(NPC_ERR_PASSWORD));
    let mut b = PdfBuilder::new();
    let catalog = b.reserve();
    let tree = b.add("<< /Type /Pages /Kids [] /Count 0 >>");
    b.set(catalog, format!("<< /Type /Catalog /Pages {tree} 0 R >>"));
    assert_eq!(open(b.finish(catalog, "")).err(), Some(NPC_ERR_NO_PAGES));

    let doc = open(sample()).unwrap();
    assert_eq!(unsafe { npc_doc_flags(doc.0) }, 0);
    assert_eq!(doc.page_count(), 9);
    // Owner-password-only files open without a password (qpdf, /P -4: everything allowed).
    let doc = open(fixture("enc-owner-only-aes128.pdf")).unwrap();
    assert_eq!(unsafe { npc_doc_flags(doc.0) }, NPC_DOC_ENCRYPTED);
    assert!(doc.page_count() > 0);
    let text = doc.worker().text(0).string();
    assert!(!text.is_empty(), "decrypted text");
    // CoreGraphics, owner password only, copying not allowed (/P -532).
    let doc = open(fixture("enc-owner-nocopy.pdf")).unwrap();
    assert_eq!(unsafe { npc_doc_flags(doc.0) }, NPC_DOC_ENCRYPTED | NPC_DOC_NO_COPY);
    assert_eq!(doc.worker().text(0).string(), "No copy");
}

#[test]
fn null_and_out_of_range_arguments() {
    let doc = open(sample()).unwrap();
    let mut infos = vec![npc_page_info::default(); 9];
    unsafe {
        assert_eq!(npc_doc_page_count(ptr::null()), 0);
        assert_eq!(npc_doc_flags(ptr::null()), 0);
        assert_eq!(npc_doc_page_infos(ptr::null(), 0, 1, infos.as_mut_ptr()), NPC_ERR_ARGUMENT);
        assert_eq!(npc_doc_page_infos(doc.0, 0, 1, ptr::null_mut()), NPC_ERR_ARGUMENT);
        assert_eq!(npc_doc_page_infos(doc.0, 0, 10, infos.as_mut_ptr()), NPC_ERR_PAGE_RANGE);
        assert_eq!(npc_doc_page_infos(doc.0, 9, 1, infos.as_mut_ptr()), NPC_ERR_PAGE_RANGE);
        assert_eq!(npc_doc_page_infos(doc.0, u32::MAX, 2, infos.as_mut_ptr()), NPC_ERR_PAGE_RANGE);
        assert_eq!(npc_doc_page_infos(doc.0, 8, 1, infos.as_mut_ptr()), NPC_OK);
        assert_eq!(npc_doc_page_infos(doc.0, 9, 0, infos.as_mut_ptr()), NPC_OK);
        npc_doc_trim(ptr::null_mut());

        let mut err = 0;
        assert!(npc_worker_new(ptr::null_mut(), &mut err).is_null());
        assert_eq!(err, NPC_ERR_ARGUMENT);
        npc_worker_trim(ptr::null_mut());
        assert!(npc_text_extract(ptr::null_mut(), 0, &mut err).is_null());
        assert_eq!(err, NPC_ERR_ARGUMENT);
        let w = doc.worker();
        assert!(npc_text_extract(w.0, 9, &mut err).is_null());
        assert_eq!(err, NPC_ERR_PAGE_RANGE);

        let mut n = 7;
        assert!(npc_text_utf16(ptr::null(), &mut n).is_null());
        assert_eq!(n, 0);
        n = 7;
        assert!(npc_text_items(ptr::null(), &mut n).is_null());
        assert_eq!(n, 0);
        n = 7;
        assert!(npc_text_lines(ptr::null(), &mut n).is_null());
        assert_eq!(n, 0);
        let mut off = 0;
        assert_eq!(npc_text_hit(ptr::null(), 1.0, 1.0, 0, &mut off), NPC_ERR_ARGUMENT);
        let t = w.text(1);
        assert_eq!(npc_text_hit(t.0, f32::NAN, 1.0, NPC_HIT_NEAREST, &mut off), NPC_ERR_ARGUMENT);
        assert_eq!(npc_text_hit(t.0, 1.0, 1.0, NPC_HIT_NEAREST, ptr::null_mut()), NPC_ERR_ARGUMENT);
        let (mut s, mut e) = (9, 9);
        npc_text_word(ptr::null(), 5, &mut s, &mut e);
        assert_eq!((s, e), (5, 5));
        npc_text_line_range(ptr::null(), 6, &mut s, &mut e);
        assert_eq!((s, e), (6, 6));
        assert_eq!(npc_text_rects(ptr::null(), 0, 10, ptr::null_mut(), 0), 0);
        // Offsets past the end are clamped to the last item.
        let len = t.utf16().len() as u32;
        let (ws, we) = t.word(len + 100);
        assert!(ws < we && we == len);
        // Counting without a buffer, then a short buffer.
        let n = npc_text_rects(t.0, 0, len, ptr::null_mut(), 0);
        assert!(n > 3);
        let mut two = [npc_quad::default(); 2];
        assert_eq!(npc_text_rects(t.0, 0, len, two.as_mut_ptr(), 2), n);
        assert_ne!(two[1], npc_quad::default());
    }
    // An empty page: no text, no hits.
    let blank = open(simple(&[PageSpec::new("", "")])).unwrap();
    let t = blank.worker().text(0);
    assert!(t.utf16().is_empty() && t.items().is_empty() && t.lines().is_empty());
    assert_eq!(t.hit(10.0, 10.0, true), Err(NPC_ERR_NOT_FOUND));
    assert_eq!(t.word(0), (0, 0));
    assert_eq!(t.line_range(3), (0, 0));
}

#[test]
fn free_functions_accept_null() {
    unsafe {
        npc_doc_free(ptr::null_mut());
        npc_worker_free(ptr::null_mut());
        npc_text_free(ptr::null_mut());
        npc_blob_free(ptr::null_mut());
    }
}

static LOGGED: Mutex<Vec<(i32, String)>> = Mutex::new(Vec::new());

unsafe extern "C" fn record_log(level: i32, utf8: *const u8, len: usize) {
    let s = String::from_utf8_lossy(unsafe { std::slice::from_raw_parts(utf8, len) }).into_owned();
    LOGGED.lock().unwrap().push((level, s));
}

#[test]
fn panics_become_error_codes_and_are_logged() {
    npc_set_log(Some(record_log));
    let doc = open(sample()).unwrap();
    let w = doc.worker();
    assert_eq!(testing::guarded(|| panic!("boom in the core")), NPC_ERR_PANIC);
    // The document is still usable.
    assert_eq!(w.render(tile(0, 0, 0.2, 0.0, 0.0, 32, 32)).0, NPC_OK);
    assert!(!w.text(1).string().is_empty());
    let logged = LOGGED.lock().unwrap().clone();
    assert!(logged.iter().any(|(level, s)| *level == 2 && s.contains("boom in the core")), "{logged:?}");
}

#[test]
fn workers_refuse_other_threads() {
    npc_set_log(Some(record_log));
    let doc = open(sample()).unwrap();
    let w = doc.worker();
    let raw = w.0 as usize;
    std::thread::spawn(move || {
        let worker = raw as *mut npc_worker;
        let t = tile(0, 0, 1.0, 0.0, 0.0, 4, 4);
        let mut buf = vec![0u8; 64];
        assert_eq!(unsafe { npc_render(worker, &t, buf.as_mut_ptr(), buf.len()) }, NPC_ERR_WRONG_THREAD);
        assert!(buf.iter().all(|&b| b == 255));
        let mut err = 0;
        assert!(unsafe { npc_text_extract(worker, 0, &mut err) }.is_null());
        assert_eq!(err, NPC_ERR_WRONG_THREAD);
        unsafe { npc_worker_trim(worker) }; // ignored
        unsafe { npc_worker_free(worker) }; // refused: leaked and logged, never freed here
    })
    .join()
    .unwrap();
    // The worker survived the foreign free and still works on its own thread.
    assert_eq!(w.render(tile(0, 0, 1.0, 0.0, 0.0, 4, 4)).0, NPC_OK);
    let logged = LOGGED.lock().unwrap().clone();
    assert!(logged.iter().any(|(level, s)| *level == 2 && s.contains("another thread")), "{logged:?}");
}
