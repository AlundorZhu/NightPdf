//! Text weight with and without `RENDER_EMBOLDEN`, against CoreGraphics.
//!
//! The references are the mean ink (255 − G, averaged over the page) of tracemonkey.pdf page
//! index 0 drawn by CoreGraphics into an sRGB bitmap on macOS, recorded once with a scratch Swift
//! script: with font smoothing (the macOS default: what Mac text looks like) and without it (what
//! iOS draws, which has no font smoothing). The flag is the Mac's; iOS never sets it.

mod support;

use nightpdf_core::*;
use support::pdf::{PageSpec, simple};
use support::*;

const SCALES: [f64; 4] = [1.0, 2.0, 3.0, 8.0];
const CG_SMOOTHED: [f64; 4] = [17.772, 18.085, 18.070, 17.165];
const CG_UNSMOOTHED: [f64; 4] = [14.492, 14.801, 14.797, 14.860];

fn ink(buf: &[u8]) -> f64 {
    buf.chunks_exact(4).map(|p| f64::from(255 - p[1])).sum::<f64>() / (buf.len() / 4) as f64
}

fn check(flags: u32, reference: [f64; 4], tolerance: f64) {
    let doc = open(fetched("tracemonkey")).unwrap();
    let w = doc.worker();
    for (scale, expected) in SCALES.into_iter().zip(reference) {
        let (_, _, buf) = w.render_page(&doc, 0, scale, flags);
        let got = ink(&buf);
        let off = got / expected - 1.0;
        assert!(off.abs() <= tolerance, "flags {flags} at {scale}×: ink {got:.3} vs {expected:.3} ({:+.1} %)", off * 100.0);
    }
}

#[test]
fn emboldened_text_matches_smoothed_coregraphics() {
    check(RENDER_EMBOLDEN, CG_SMOOTHED, 0.05);
}

#[test]
fn plain_text_matches_unsmoothed_coregraphics() {
    check(0, CG_UNSMOOTHED, 0.03);
}

#[test]
fn the_flag_leaves_everything_but_filled_text_alone() {
    let pages = [
        // Filled and stroked shapes, a colour fill, a thin line.
        PageSpec::new(
            "",
            "0.2 0.4 0.8 rg 72 500 200 150 re f 0 g 300 500 100 100 re f 2 w 0 0 1 RG 100 100 m 500 400 l S 0.25 w 72 700 m 540 700 l S",
        ),
        // Text that is only stroked (Tr 1) or invisible (Tr 3).
        PageSpec::new("", "BT 1 Tr 0.5 w /F1 36 Tf 72 600 Td (Outline) Tj ET BT 3 Tr /F1 12 Tf 72 500 Td (hidden) Tj ET"),
    ];
    let doc = open(simple(&pages)).unwrap();
    let w = doc.worker();
    for page in 0..2 {
        for scale in [1.0, 3.0] {
            let (_, _, plain) = w.render_page(&doc, page, scale, 0);
            let (_, _, bold) = w.render_page(&doc, page, scale, RENDER_EMBOLDEN);
            assert!(plain == bold, "page {page} at {scale}× changed with the flag");
            assert!(plain.chunks(4).any(|p| p[0] < 128), "page {page} drew something");
        }
    }
}

#[test]
fn flag_states_never_share_cached_glyphs() {
    let doc = open(fetched("tracemonkey")).unwrap();
    let w = doc.worker();
    let (_, _, plain) = w.render_page(&doc, 0, 2.0, 0);
    let (_, _, bold) = w.render_page(&doc, 0, 2.0, RENDER_EMBOLDEN);
    let (_, _, plain_again) = w.render_page(&doc, 0, 2.0, 0);
    assert!(plain == plain_again);
    assert!(plain != bold);
    let (_, _, fresh_bold) = doc.worker().render_page(&doc, 0, 2.0, RENDER_EMBOLDEN);
    assert!(bold == fresh_bold);
}

#[test]
fn the_flag_combines_with_night() {
    let doc = open(fetched("tracemonkey")).unwrap();
    let w = doc.worker();
    let (_, _, mut expected) = w.render_page(&doc, 0, 2.0, RENDER_EMBOLDEN);
    let (_, _, night) = w.render_page(&doc, 0, 2.0, RENDER_EMBOLDEN | RENDER_NIGHT);
    night::apply_hybrid(&mut expected);
    assert!(night == expected);
}
