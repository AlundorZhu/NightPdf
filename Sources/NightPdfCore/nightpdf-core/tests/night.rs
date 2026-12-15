//! Night mode keeps raster images as the light render drew them and transforms the rest as before.

mod support;

use nightpdf_core::night;
use support::images::*;
use support::*;

const SCALE: f64 = 2.0;
const SIDE: u32 = 400;

/// What the footprint render (`build(f, true)`) says about a pixel: inside the image, on its
/// anti-aliased edge, or outside it.
#[derive(PartialEq, Debug)]
enum Region {
    Inside,
    Edge,
    Outside,
}

fn region(footprint: &[u8], i: usize) -> Region {
    let p = &footprint[4 * i..4 * i + 3];
    match p {
        [0, 0, 0] => Region::Inside,
        [r, g, b] if r == g && g == b && *r < 255 => Region::Edge,
        _ => Region::Outside,
    }
}

fn page(bytes: Vec<u8>, flags: u32) -> Vec<u8> {
    let doc = open(bytes).unwrap();
    let (w, h, px) = doc.worker().render_page(&doc, 0, SCALE, flags);
    assert_eq!((w, h), (SIDE, SIDE));
    px
}

/// The fixture's light render, the old night output (`apply_hybrid` of the light render) and the
/// footprint.
fn references(f: &Fixture) -> (Vec<u8>, Vec<u8>, Vec<u8>) {
    let light = page(build(f, false), 0);
    let mut old = light.clone();
    night::apply_hybrid(&mut old);
    (light, old, page(build(f, true), 0))
}

/// Checks `night` (the fixture's night render) region by region.
fn check(f: &Fixture, night: &[u8]) {
    let (light, old, footprint) = references(f);
    let drawn = f.content.contains("{IM}") || f.form.is_some();
    let kept = drawn && matches!(f.image, Img::Rgb(..) | Img::Dct | Img::SoftMasked);
    let px = |b: &[u8], i: usize| [b[4 * i], b[4 * i + 1], b[4 * i + 2], b[4 * i + 3]];
    let (mut inside, mut outside) = (0, 0);
    for i in 0..(SIDE * SIDE) as usize {
        let (x, y) = (i as u32 % SIDE, i as u32 / SIDE);
        let at = format!("{} ({x}, {y})", f.name);
        match region(&footprint, i) {
            Region::Inside if kept && f.image == Img::SoftMasked && x < 40 * 2 + 60 * 2 => {
                // Left half of the soft mask: alpha 128, light and night blended by it.
                let want: Vec<u8> = (0..4)
                    .map(|c| {
                        let (l, o) = (light[4 * i + c] as u32, old[4 * i + c] as u32);
                        ((l * 128 + o * 127 + 127) / 255) as u8
                    })
                    .collect();
                assert_eq!(px(night, i).to_vec(), want, "{at}: half-transparent image");
                inside += 1;
            }
            Region::Inside if kept => {
                assert_eq!(px(night, i), px(&light, i), "{at}: image pixel");
                inside += 1;
            }
            Region::Outside | Region::Inside => {
                assert_eq!(px(night, i), px(&old, i), "{at}: old night pixel");
                outside += 1;
            }
            // The image is drawn without anti-aliasing, so it and its cover own every pixel
            // they touch: its edge is light too, with no fringe. Clip edges are anti-aliased.
            Region::Edge if kept && !f.name.starts_with("clip") && f.image != Img::SoftMasked => {
                assert_eq!(px(night, i), px(&light, i), "{at}: image edge pixel");
            }
            Region::Edge => {}
        }
    }
    assert!(outside > 1000, "{}: {outside} pixels outside", f.name);
    if kept {
        assert!(inside > 1000, "{}: {inside} image pixels", f.name);
    }
}

#[test]
fn night_keeps_images_and_transforms_the_rest_as_before() {
    for f in fixtures() {
        check(&f, &page(build(&f, false), RENDER_NIGHT));
    }
}

#[test]
fn clipped_away_corners_are_night_paper() {
    for name in ["clip-rect", "clip-circle"] {
        let f = fixtures().into_iter().find(|f| f.name == name).unwrap();
        let night = page(build(&f, false), RENDER_NIGHT);
        let light = page(build(&f, false), 0);
        // The image spans x 40…160, y 40…140 pt (y up); its corners are outside both clips.
        for (x, y) in [(42.0, 42.0), (158.0, 42.0), (42.0, 138.0), (158.0, 138.0)] {
            let i = (((200.0 - y) * SCALE) as u32 * SIDE + (x * SCALE) as u32) as usize * 4;
            assert_eq!(night[i..i + 4], [25, 25, 25, 255], "{name} ({x}, {y})");
        }
        // And its centre is the image as the light render drew it.
        let i = ((200 - 90) * 2 * SIDE + 100 * 2) as usize * 4;
        assert_eq!(night[i..i + 4], light[i..i + 4], "{name} centre");
        assert_ne!(night[i..i + 4], [25, 25, 25, 255], "{name} centre");
    }
}

#[test]
fn stencil_and_bilevel_images_are_inverted_like_ink() {
    for name in ["stencil", "bilevel"] {
        let f = fixtures().into_iter().find(|f| f.name == name).unwrap();
        let (light, old, _) = references(&f);
        let night = page(build(&f, false), RENDER_NIGHT);
        assert_eq!(night, old, "{name}");
        assert_ne!(night, light, "{name}");
    }
    // Beside a kept image on the same page: the photo at x 160…190, y 10…40 pt is kept.
    let f = Fixture {
        name: "stencil-beside-photo",
        image: Img::Stencil,
        content: "q 1 0 0 rg 120 0 0 100 40 40 cm {IM} Q q 30 0 0 30 160 10 cm /Ph Do Q",
        form: None,
    };
    let (light, old, _) = references(&f);
    let night = page(build(&f, false), RENDER_NIGHT);
    let (x0, x1, y0, y1) = (160 * 2, 190 * 2, (200 - 40) * 2, (200 - 10) * 2);
    for y in 0..SIDE {
        for x in 0..SIDE {
            let i = ((y * SIDE + x) * 4) as usize;
            if (x0..x1).contains(&x) && (y0..y1).contains(&y) {
                assert_eq!(night[i..i + 4], light[i..i + 4], "photo ({x}, {y})");
            } else if !(x0 - 1..=x1).contains(&x) || !(y0 - 1..=y1).contains(&y) {
                assert_eq!(night[i..i + 4], old[i..i + 4], "stencil page ({x}, {y})");
            }
        }
    }
    assert_ne!(night, old);
}

#[test]
fn a_page_without_images_is_byte_identical_to_the_old_night() {
    let f = fixtures().into_iter().find(|f| f.name == "no-image").unwrap();
    let (_, old, _) = references(&f);
    assert_eq!(page(build(&f, false), RENDER_NIGHT), old);
}

#[test]
fn four_tiles_are_the_page_in_one_tile() {
    for f in fixtures() {
        let doc = open(build(&f, false)).unwrap();
        let w = doc.worker();
        let (_, _, whole) = w.render_page(&doc, 0, SCALE, RENDER_NIGHT);
        let mut stitched = vec![0u8; whole.len()];
        let half = SIDE / 2;
        for (tx, ty) in [(0, 0), (half, 0), (0, half), (half, half)] {
            let (rc, buf) = w.render(tile(0, RENDER_NIGHT, SCALE, tx as f64, ty as f64, half, half));
            assert_eq!(rc, OK);
            for row in 0..half {
                let src = &buf[(row * half * 4) as usize..((row + 1) * half * 4) as usize];
                let at = (((ty + row) * SIDE + tx) * 4) as usize;
                stitched[at..at + src.len()].copy_from_slice(src);
            }
        }
        assert!(stitched == whole, "{}: tiles differ from the whole page", f.name);
        check(&f, &stitched);
    }
}

#[test]
fn masked_night_keeps_covered_pixels_and_blends_partial_ones() {
    let mut rng = Rng(0x2545_F491_4F6C_DD1D);
    for n in [1usize, 7, 8, 9, 64, 1001] {
        let px: Vec<u8> = (0..n * 4).map(|i| if i % 4 == 3 { 255 } else { rng.next() as u8 }).collect();
        let mut old = px.clone();
        night::apply_hybrid(&mut old);
        // Runs of uncovered, fully covered and partly covered pixels, in chunks and alone.
        let alpha: Vec<u8> = (0..n)
            .map(|i| match (i / 8) % 4 {
                0 => 0,
                1 => 255,
                2 => rng.next() as u8,
                _ => [0, 255, 1, 254, 128][i % 5],
            })
            .collect();
        let cover: Vec<u8> = alpha.iter().flat_map(|&a| [0, 0, 0, a]).collect();
        let mut got = px.clone();
        night::apply_hybrid_masked(&mut got, &cover);
        for i in 0..n {
            let a = alpha[i] as u32;
            for c in 0..4 {
                let (o, t) = (px[4 * i + c] as u32, old[4 * i + c] as u32);
                let want = ((o * a + t * (255 - a) + 127) / 255) as u8;
                assert_eq!(got[4 * i + c], want, "n {n} pixel {i} channel {c} alpha {a}");
            }
        }
        let mut none = px.clone();
        night::apply_hybrid_masked(&mut none, &vec![0; n * 4]);
        assert_eq!(none, old, "n {n}: no cover is apply_hybrid");
        let mut all = px.clone();
        night::apply_hybrid_masked(&mut all, &vec![255; n * 4]);
        assert_eq!(all, px, "n {n}: full cover keeps everything");
    }
}
