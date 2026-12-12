//! Every `extern "C"` function of include/nightpdf_core.h (the source of truth; keep in sync)
//! and the `#[repr(C)]` mirrors of its types. Each export checks its arguments, runs inside
//! `catch_unwind` and turns failures into NPC_ERR_* codes.

#![allow(non_camel_case_types)]

use std::ffi::c_void;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::ptr;
use std::sync::Arc;

use crate::bytes::{ReleaseFn, SwiftBytes};
use crate::doc::Document;
use crate::log::{self, LogFn};
use crate::nav::Nav;
use crate::render;
use crate::text::{self, TextPage};
use crate::worker::Worker;

pub const NPC_ABI_VERSION: u32 = 1;

pub const NPC_OK: i32 = 0;
pub const NPC_ERR_ARGUMENT: i32 = -1;
pub const NPC_ERR_INVALID_PDF: i32 = -2;
pub const NPC_ERR_PASSWORD: i32 = -3;
pub const NPC_ERR_NO_PAGES: i32 = -4;
pub const NPC_ERR_PAGE_RANGE: i32 = -5;
pub const NPC_ERR_WRONG_THREAD: i32 = -6;
pub const NPC_ERR_NOT_FOUND: i32 = -7;
pub const NPC_ERR_PANIC: i32 = -99;

pub const NPC_DOC_ENCRYPTED: u32 = 1;
pub const NPC_DOC_NO_COPY: u32 = 2;
pub const NPC_DOC_NO_PRINT: u32 = 4;

pub const NPC_FIT_XYZ: u8 = 0;
pub const NPC_FIT_FIT: u8 = 1;
pub const NPC_FIT_H: u8 = 2;
pub const NPC_FIT_V: u8 = 3;
pub const NPC_FIT_R: u8 = 4;
pub const NPC_FIT_B: u8 = 5;
pub const NPC_FIT_BH: u8 = 6;
pub const NPC_FIT_BV: u8 = 7;
pub const NPC_DEST_HAS_LEFT: u32 = 1;
pub const NPC_DEST_HAS_TOP: u32 = 2;

pub const NPC_ACTION_NONE: u8 = 0;
pub const NPC_ACTION_GOTO: u8 = 1;
pub const NPC_ACTION_URI: u8 = 2;
pub const NPC_ACTION_NAMED: u8 = 3;
pub const NPC_ACTION_OTHER: u8 = 4;
pub const NPC_NAMED_NEXT: u8 = 1;
pub const NPC_NAMED_PREV: u8 = 2;
pub const NPC_NAMED_FIRST: u8 = 3;
pub const NPC_NAMED_LAST: u8 = 4;

pub const NPC_RENDER_NIGHT: u32 = 1;
pub const NPC_RENDER_NO_ANNOTATIONS: u32 = 2;
pub const NPC_RENDER_EMBOLDEN: u32 = 4;

pub const NPC_ITEM_SYNTHETIC: u32 = 1;
pub const NPC_ITEM_NEWLINE: u32 = 2;
pub const NPC_ITEM_INVISIBLE: u32 = 4;

pub const NPC_HIT_NEAREST: u32 = 1;

// Opaque handles. Each is a cast of the Rust type named in its comment.
#[repr(C)]
pub struct npc_doc {
    _private: [u8; 0], // Arc<Document> (Arc::into_raw)
}
#[repr(C)]
pub struct npc_worker {
    _private: [u8; 0], // Box<Worker>
}
#[repr(C)]
pub struct npc_text {
    _private: [u8; 0], // Box<TextPage>
}
#[repr(C)]
pub struct npc_blob {
    _private: [u8; 0], // Box<Blob>
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct npc_page_info {
    pub crop_x0: f64,
    pub crop_y0: f64,
    pub crop_x1: f64,
    pub crop_y1: f64,
    pub width: f64,
    pub height: f64,
    pub transform: [f64; 6],
    pub rotation: i32,
    pub reserved: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct npc_dest {
    pub page: i32,
    pub fit: u8,
    pub flags: u8,
    pub reserved: u16,
    pub left: f32,
    pub top: f32,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct npc_action {
    pub kind: u8,
    pub named: u8,
    pub reserved: u16,
    pub dest: npc_dest,
    pub str_off: u32,
    pub str_len: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct npc_rect {
    pub x0: f32,
    pub y0: f32,
    pub x1: f32,
    pub y1: f32,
}

/// bl, br, tr, tl.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct npc_quad {
    pub x0: f32,
    pub y0: f32,
    pub x1: f32,
    pub y1: f32,
    pub x2: f32,
    pub y2: f32,
    pub x3: f32,
    pub y3: f32,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct npc_link {
    pub rect: npc_rect,
    pub quad_first: u32,
    pub quad_count: u32,
    pub action: npc_action,
}

#[repr(C)]
#[derive(Debug)]
pub struct npc_links {
    pub links: *const npc_link,
    pub count: u32,
    pub quads: *const npc_quad,
    pub quad_count: u32,
    pub strings: *const u8,
    pub strings_len: u32,
    pub blob: *mut npc_blob,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct npc_outline_item {
    pub depth: u32,
    pub title_off: u32,
    pub title_len: u32,
    pub has_title: u8,
    pub is_open: u8,
    pub reserved: u16,
    pub action: npc_action,
}

#[repr(C)]
#[derive(Debug)]
pub struct npc_outline {
    pub items: *const npc_outline_item,
    pub count: u32,
    pub strings: *const u8,
    pub strings_len: u32,
    pub blob: *mut npc_blob,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct npc_tile {
    pub page: u32,
    pub flags: u32,
    pub scale: f64,
    pub origin_x: f64,
    pub origin_y: f64,
    pub width: u32,
    pub height: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct npc_text_item {
    pub utf16_start: u32,
    pub utf16_len: u16,
    pub flags: u16,
    pub line: u32,
    pub quad: npc_quad,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct npc_text_line {
    pub item_first: u32,
    pub item_count: u32,
    pub bounds: npc_rect,
}

// The sizes the header's comments state (and clang measures).
const _: () = assert!(size_of::<npc_page_info>() == 104);
const _: () = assert!(size_of::<npc_dest>() == 16);
const _: () = assert!(size_of::<npc_action>() == 28);
const _: () = assert!(size_of::<npc_link>() == 52);
const _: () = assert!(size_of::<npc_outline_item>() == 44);
const _: () = assert!(size_of::<npc_tile>() == 40);
const _: () = assert!(size_of::<npc_text_item>() == 44);
const _: () = assert!(size_of::<npc_text_line>() == 24);
const _: () = assert!(size_of::<npc_quad>() == 32);
const _: () = assert!(size_of::<npc_rect>() == 16);
const _: () = assert!(size_of::<npc_links>() == 56);
const _: () = assert!(size_of::<npc_outline>() == 40);

// Documents and texts are shared across threads through raw pointers, so check by hand.
const _: () = {
    const fn send_sync<T: Send + Sync>() {}
    send_sync::<Document>();
    send_sync::<TextPage>();
};

/// Owner of the arrays handed out in `npc_links` / `npc_outline`.
enum Blob {
    Links(#[allow(dead_code)] Vec<npc_link>, #[allow(dead_code)] Vec<npc_quad>, #[allow(dead_code)] Vec<u8>),
    Outline(#[allow(dead_code)] Vec<npc_outline_item>, #[allow(dead_code)] Vec<u8>),
}

fn guarded<T>(on_panic: T, body: impl FnOnce() -> T) -> T {
    catch_unwind(AssertUnwindSafe(body)).unwrap_or(on_panic)
}

fn ptr_or_null<T>(v: &[T]) -> *const T {
    if v.is_empty() { ptr::null() } else { v.as_ptr() }
}

unsafe fn set(out: *mut i32, code: i32) {
    if !out.is_null() {
        unsafe { *out = code };
    }
}

unsafe fn document<'a>(doc: *const npc_doc) -> Option<&'a Document> {
    unsafe { (doc as *const Document).as_ref() }
}

unsafe fn text_page<'a>(text: *const npc_text) -> Option<&'a TextPage> {
    unsafe { (text as *const TextPage).as_ref() }
}

// ---------------------------------------------------------------- misc

#[unsafe(no_mangle)]
pub extern "C" fn npc_abi_version() -> u32 {
    NPC_ABI_VERSION
}

#[unsafe(no_mangle)]
pub extern "C" fn npc_set_log(f: Option<LogFn>) {
    guarded((), || log::set(f));
}

/// # Safety
/// `blob` is NULL or a blob from `npc_doc_links` / `npc_doc_outline`, freed once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn npc_blob_free(blob: *mut npc_blob) {
    if blob.is_null() {
        return;
    }
    guarded((), || drop(unsafe { Box::from_raw(blob as *mut Blob) }));
}

// ---------------------------------------------------------------- documents

/// # Safety
/// See the header: `bytes[0..len)` readable until `release(owner)`, which Rust calls exactly once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn npc_doc_open(
    bytes: *const u8,
    len: usize,
    owner: *mut c_void,
    release: Option<ReleaseFn>,
    err: *mut i32,
) -> *mut npc_doc {
    // Built first, so `release(owner)` runs on every path, including a caught panic.
    let wrapped = Arc::new(unsafe { SwiftBytes::new(bytes, len, owner, release) });
    let opened = catch_unwind(AssertUnwindSafe(move || {
        if bytes.is_null() || len == 0 {
            return Err(NPC_ERR_ARGUMENT);
        }
        Document::open(wrapped)
    }));
    let (doc, code) = match opened {
        Ok(Ok(doc)) => (Arc::into_raw(Arc::new(doc)) as *mut npc_doc, NPC_OK),
        Ok(Err(code)) => (ptr::null_mut(), code),
        Err(_) => (ptr::null_mut(), NPC_ERR_PANIC),
    };
    unsafe { set(err, code) };
    doc
}

/// # Safety
/// `doc` is NULL or a live handle from `npc_doc_open`, freed once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn npc_doc_free(doc: *mut npc_doc) {
    if doc.is_null() {
        return;
    }
    guarded((), || drop(unsafe { Arc::from_raw(doc as *const Document) }));
}

/// # Safety
/// `doc` is a live handle.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn npc_doc_page_count(doc: *const npc_doc) -> u32 {
    unsafe { document(doc) }.map_or(0, Document::page_count)
}

/// # Safety
/// `doc` is a live handle.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn npc_doc_flags(doc: *const npc_doc) -> u32 {
    unsafe { document(doc) }.map_or(0, |d| d.flags)
}

/// # Safety
/// `doc` is a live handle; `out` has room for `count` infos.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn npc_doc_page_infos(
    doc: *const npc_doc,
    first: u32,
    count: u32,
    out: *mut npc_page_info,
) -> i32 {
    let Some(doc) = (unsafe { document(doc) }) else { return NPC_ERR_ARGUMENT };
    if out.is_null() {
        return NPC_ERR_ARGUMENT;
    }
    let Some(end) = first.checked_add(count).filter(|&end| end <= doc.page_count()) else {
        return NPC_ERR_PAGE_RANGE;
    };
    let infos = &doc.infos[first as usize..end as usize];
    unsafe { ptr::copy_nonoverlapping(infos.as_ptr(), out, infos.len()) };
    NPC_OK
}

/// # Safety
/// `doc` is a live handle.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn npc_doc_trim(doc: *mut npc_doc) {
    if let Some(doc) = unsafe { document(doc) } {
        guarded((), || doc.trim());
    }
}

// ---------------------------------------------------------------- links and outline

/// # Safety
/// `doc` is a live handle; `out` is writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn npc_doc_links(doc: *const npc_doc, page: u32, out: *mut npc_links) -> i32 {
    if out.is_null() {
        return NPC_ERR_ARGUMENT;
    }
    let out = unsafe { &mut *out };
    *out = npc_links {
        links: ptr::null(),
        count: 0,
        quads: ptr::null(),
        quad_count: 0,
        strings: ptr::null(),
        strings_len: 0,
        blob: ptr::null_mut(),
    };
    let Some(doc) = (unsafe { document(doc) }) else { return NPC_ERR_ARGUMENT };
    if page >= doc.page_count() {
        return NPC_ERR_PAGE_RANGE;
    }
    guarded(NPC_ERR_PANIC, || {
        let pdf = doc.pdf();
        let (links, quads, strings) = Nav::new(doc, &pdf).links(page as usize);
        if links.is_empty() {
            return NPC_OK;
        }
        *out = npc_links {
            links: links.as_ptr(),
            count: links.len() as u32,
            quads: ptr_or_null(&quads),
            quad_count: quads.len() as u32,
            strings: ptr_or_null(&strings),
            strings_len: strings.len() as u32,
            blob: Box::into_raw(Box::new(Blob::Links(links, quads, strings))) as *mut npc_blob,
        };
        NPC_OK
    })
}

/// # Safety
/// `doc` is a live handle; `out` is writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn npc_doc_outline(doc: *const npc_doc, out: *mut npc_outline) -> i32 {
    if out.is_null() {
        return NPC_ERR_ARGUMENT;
    }
    let out = unsafe { &mut *out };
    *out = npc_outline { items: ptr::null(), count: 0, strings: ptr::null(), strings_len: 0, blob: ptr::null_mut() };
    let Some(doc) = (unsafe { document(doc) }) else { return NPC_ERR_ARGUMENT };
    guarded(NPC_ERR_PANIC, || {
        let pdf = doc.pdf();
        let (items, strings) = Nav::new(doc, &pdf).outline();
        if items.is_empty() {
            return NPC_OK;
        }
        *out = npc_outline {
            items: items.as_ptr(),
            count: items.len() as u32,
            strings: ptr_or_null(&strings),
            strings_len: strings.len() as u32,
            blob: Box::into_raw(Box::new(Blob::Outline(items, strings))) as *mut npc_blob,
        };
        NPC_OK
    })
}

// ---------------------------------------------------------------- workers

/// # Safety
/// `doc` is a live handle. Call on the thread that will use the worker.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn npc_worker_new(doc: *mut npc_doc, err: *mut i32) -> *mut npc_worker {
    if doc.is_null() {
        unsafe { set(err, NPC_ERR_ARGUMENT) };
        return ptr::null_mut();
    }
    let made = catch_unwind(AssertUnwindSafe(|| {
        let doc = doc as *const Document;
        unsafe { Arc::increment_strong_count(doc) };
        Box::into_raw(Box::new(Worker::new(unsafe { Arc::from_raw(doc) }))) as *mut npc_worker
    }));
    let (worker, code) = match made {
        Ok(worker) => (worker, NPC_OK),
        Err(_) => (ptr::null_mut(), NPC_ERR_PANIC),
    };
    unsafe { set(err, code) };
    worker
}

/// # Safety
/// `worker` is NULL or a live worker, freed once, on its own thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn npc_worker_free(worker: *mut npc_worker) {
    let Some(w) = (unsafe { (worker as *mut Worker).as_ref() }) else { return };
    if !w.on_own_thread() {
        // Its caches are single-threaded; leaking is the only safe answer to a misuse.
        log::error("npc_worker_free called on another thread; the worker is leaked");
        return;
    }
    guarded((), || drop(unsafe { Box::from_raw(worker as *mut Worker) }));
}

/// # Safety
/// `worker` is a live worker, on its own thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn npc_worker_trim(worker: *mut npc_worker) {
    let Some(w) = (unsafe { (worker as *mut Worker).as_mut() }) else { return };
    if w.check_thread().is_ok() {
        guarded((), || w.trim());
    }
}

// ---------------------------------------------------------------- rendering

/// # Safety
/// `worker` is a live worker on its own thread; `out` is writable for `out_len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn npc_render(
    worker: *mut npc_worker,
    tile: *const npc_tile,
    out: *mut u8,
    out_len: usize,
) -> i32 {
    if out.is_null() {
        return NPC_ERR_ARGUMENT;
    }
    let buffer = unsafe { std::slice::from_raw_parts_mut(out, out_len) };
    let flags = unsafe { tile.as_ref() }.map_or(0, |t| t.flags);
    let code = unsafe { render_checked(worker, tile, buffer) };
    if code != NPC_OK {
        guarded((), || render::fill_paper(buffer, flags));
    }
    code
}

unsafe fn render_checked(worker: *mut npc_worker, tile: *const npc_tile, buffer: &mut [u8]) -> i32 {
    let (Some(worker), Some(tile)) = (unsafe { (worker as *mut Worker).as_mut() }, unsafe { tile.as_ref() }) else {
        return NPC_ERR_ARGUMENT;
    };
    if let Err(code) = worker.check_thread() {
        return code;
    }
    let Some(len) = render::checked_len(tile).filter(|&len| len <= buffer.len()) else {
        return NPC_ERR_ARGUMENT;
    };
    let code = guarded(NPC_ERR_PANIC, || render::render(worker, tile, &mut buffer[..len]));
    if code == NPC_ERR_PANIC {
        guarded((), || worker.reset_after_panic());
    }
    code
}

// ---------------------------------------------------------------- text

/// # Safety
/// `worker` is a live worker on its own thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn npc_text_extract(worker: *mut npc_worker, page: u32, err: *mut i32) -> *mut npc_text {
    let result = match unsafe { (worker as *mut Worker).as_mut() } {
        None => Err(NPC_ERR_ARGUMENT),
        Some(worker) => worker.check_thread().and_then(|()| {
            if page >= worker.doc.page_count() {
                return Err(NPC_ERR_PAGE_RANGE);
            }
            let extracted = catch_unwind(AssertUnwindSafe(|| {
                let (cell, _, _) = worker.prepare(None);
                cell.with_dependent(|pdf, caches| {
                    pdf.pages().get(page as usize).map(|p| text::extract_page(p, &caches.text))
                })
            }));
            match extracted {
                Ok(Some(text)) => Ok(text),
                Ok(None) => Err(NPC_ERR_PAGE_RANGE),
                Err(_) => {
                    guarded((), || worker.reset_after_panic());
                    Err(NPC_ERR_PANIC)
                }
            }
        }),
    };
    match result {
        Ok(text) => {
            unsafe { set(err, NPC_OK) };
            Box::into_raw(Box::new(text)) as *mut npc_text
        }
        Err(code) => {
            unsafe { set(err, code) };
            ptr::null_mut()
        }
    }
}

/// # Safety
/// `text` is NULL or a live text, freed once after its last reader returned.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn npc_text_free(text: *mut npc_text) {
    if !text.is_null() {
        guarded((), || drop(unsafe { Box::from_raw(text as *mut TextPage) }));
    }
}

/// # Safety
/// `text` is a live text; `len` is writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn npc_text_utf16(text: *const npc_text, len: *mut u32) -> *const u16 {
    let units = unsafe { text_page(text) }.map_or(&[][..], |t| &t.utf16[..]);
    if !len.is_null() {
        unsafe { *len = units.len() as u32 };
    }
    ptr_or_null(units)
}

/// # Safety
/// `text` is a live text; `count` is writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn npc_text_items(text: *const npc_text, count: *mut u32) -> *const npc_text_item {
    let items = unsafe { text_page(text) }.map_or(&[][..], |t| &t.items[..]);
    if !count.is_null() {
        unsafe { *count = items.len() as u32 };
    }
    ptr_or_null(items)
}

/// # Safety
/// `text` is a live text; `count` is writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn npc_text_lines(text: *const npc_text, count: *mut u32) -> *const npc_text_line {
    let lines = unsafe { text_page(text) }.map_or(&[][..], |t| &t.lines[..]);
    if !count.is_null() {
        unsafe { *count = lines.len() as u32 };
    }
    ptr_or_null(lines)
}

/// # Safety
/// `text` is a live text; `offset` is writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn npc_text_hit(text: *const npc_text, x: f32, y: f32, flags: u32, offset: *mut u32) -> i32 {
    let Some(text) = (unsafe { text_page(text) }) else { return NPC_ERR_ARGUMENT };
    if offset.is_null() || !x.is_finite() || !y.is_finite() {
        return NPC_ERR_ARGUMENT;
    }
    guarded(NPC_ERR_PANIC, || match text.hit(x, y, flags & NPC_HIT_NEAREST != 0) {
        Some(o) => {
            unsafe { *offset = o };
            NPC_OK
        }
        None => NPC_ERR_NOT_FOUND,
    })
}

unsafe fn write_range(start: *mut u32, end: *mut u32, range: (u32, u32)) {
    if !start.is_null() {
        unsafe { *start = range.0 };
    }
    if !end.is_null() {
        unsafe { *end = range.1 };
    }
}

/// # Safety
/// `text` is a live text; `start` and `end` are writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn npc_text_word(text: *const npc_text, offset: u32, start: *mut u32, end: *mut u32) {
    let range = match unsafe { text_page(text) } {
        Some(t) => guarded((offset, offset), || t.word(offset)),
        None => (offset, offset),
    };
    unsafe { write_range(start, end, range) };
}

/// # Safety
/// `text` is a live text; `start` and `end` are writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn npc_text_line_range(text: *const npc_text, offset: u32, start: *mut u32, end: *mut u32) {
    let range = match unsafe { text_page(text) } {
        Some(t) => guarded((offset, offset), || t.line_range(offset)),
        None => (offset, offset),
    };
    unsafe { write_range(start, end, range) };
}

/// # Safety
/// `text` is a live text; `out` is NULL (with `cap == 0`) or writable for `cap` quads.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn npc_text_rects(
    text: *const npc_text,
    start: u32,
    end: u32,
    out: *mut npc_quad,
    cap: u32,
) -> u32 {
    let Some(text) = (unsafe { text_page(text) }) else { return 0 };
    guarded(0, || {
        let quads = text.rects(start, end);
        if !out.is_null() {
            let n = quads.len().min(cap as usize);
            unsafe { ptr::copy_nonoverlapping(quads.as_ptr(), out, n) };
        }
        quads.len() as u32
    })
}

/// Test hooks; not part of the C ABI.
#[doc(hidden)]
pub mod testing {
    use std::sync::{Arc, Weak};

    use hayro::hayro_syntax::Pdf;

    use super::npc_doc;
    use crate::doc::Document;

    /// A weak reference to the document's current parse, to check that trims free it.
    ///
    /// # Safety
    /// `doc` is a live handle.
    pub unsafe fn current_pdf(doc: *const npc_doc) -> Weak<Pdf> {
        Arc::downgrade(&unsafe { &*(doc as *const Document) }.pdf())
    }

    /// Runs `body` inside the same panic guard as the exports, for the panic test.
    pub fn guarded(body: impl FnOnce() -> i32) -> i32 {
        super::guarded(super::NPC_ERR_PANIC, body)
    }
}
