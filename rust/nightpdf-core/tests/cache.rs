//! Memory tests. Alone in their own binary: `ru_maxrss` is per process, so no other test may
//! raise it.

mod support;

use nightpdf_core::*;
use support::*;

#[repr(C)]
struct RUsage {
    utime: [i64; 2],
    stime: [i64; 2],
    maxrss: i64,
    rest: [i64; 13],
}

unsafe extern "C" {
    fn getrusage(who: i32, usage: *mut RUsage) -> i32;
}

/// Peak resident set size in bytes (macOS reports bytes, Linux kilobytes).
fn peak_rss() -> u64 {
    let mut u = RUsage { utime: [0; 2], stime: [0; 2], maxrss: 0, rest: [0; 13] };
    assert_eq!(unsafe { getrusage(0, &mut u) }, 0);
    if cfg!(target_os = "macos") { u.maxrss as u64 } else { u.maxrss as u64 * 1024 }
}

#[test]
fn many_scales_do_not_grow_the_glyph_cache_without_bound() {
    let doc = open(sample()).unwrap();
    // Unbounded, one cache over these 400 scales peaked at 868 MB (02 §4). Plain (iOS) and
    // emboldened (Mac) glyphs, one worker each, as in the apps.
    for flags in [0, NPC_RENDER_EMBOLDEN] {
        let w = doc.worker();
        for k in 0..400 {
            let scale = 1.0 + 0.037 * k as f64;
            let (rc, _) = w.render(tile(2, flags, scale, 0.0, 0.0, 512, 512));
            assert_eq!(rc, NPC_OK);
        }
    }
    let peak = peak_rss();
    assert!(peak < 80 << 20, "peak RSS {} MB", peak >> 20);
}

#[test]
fn trimming_frees_the_old_parse() {
    let doc = open(sample()).unwrap();
    let w = doc.worker();
    assert_eq!(w.render(tile(0, 0, 1.0, 0.0, 0.0, 64, 64)).0, NPC_OK);
    let old = unsafe { testing::current_pdf(doc.0) };
    unsafe { npc_doc_trim(doc.0) };
    assert!(old.upgrade().is_some(), "the worker still holds the old parse");
    w.trim();
    assert!(old.upgrade().is_none(), "doc trim + worker trim drop the old parse");
    // The next call rebuilds from the new parse.
    let new = unsafe { testing::current_pdf(doc.0) };
    assert_eq!(w.render(tile(0, 0, 1.0, 0.0, 0.0, 64, 64)).0, NPC_OK);
    assert_eq!(new.strong_count(), 2);
    // A worker that is not trimmed notices the new generation on its next call.
    unsafe { npc_doc_trim(doc.0) };
    assert!(!w.text(1).string().is_empty());
    assert!(new.upgrade().is_none());
}
