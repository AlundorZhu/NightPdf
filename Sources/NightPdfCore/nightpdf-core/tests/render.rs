mod support;

use nightpdf_core::api::{CoreError, PageBox};
use nightpdf_core::night;
use support::pdf::{PageSpec, PdfBuilder, simple};
use support::*;

fn max_diff(a: &[u8], b: &[u8]) -> u8 {
    a.iter().zip(b).map(|(x, y)| x.abs_diff(*y)).max().unwrap_or(0)
}

#[test]
fn tiles_stitch_into_the_full_page() {
    for (name, bytes) in documents() {
        let doc = open(bytes).unwrap();
        let w = doc.worker();
        for page in 0..doc.page_count() {
            let (fw, fh, full) = w.render_page(&doc, page, 2.0, 0);
            let mut stitched = vec![0u8; full.len()];
            for ty in (0..fh).step_by(1024) {
                for tx in (0..fw).step_by(1024) {
                    let (tw, th) = (1024.min(fw - tx), 1024.min(fh - ty));
                    let (rc, buf) = w.render(tile(page, 0, 2.0, tx as f64, ty as f64, tw, th));
                    assert_eq!(rc, OK);
                    for row in 0..th {
                        let src = &buf[(row * tw * 4) as usize..((row + 1) * tw * 4) as usize];
                        let at = (((ty + row) * fw + tx) * 4) as usize;
                        stitched[at..at + src.len()].copy_from_slice(src);
                    }
                }
            }
            assert!(max_diff(&full, &stitched) <= 1, "{name} page {page}");
            assert!(full.chunks(4).all(|p| p[3] == 255), "{name} page {page}: output is opaque");
            assert!(full.chunks(4).any(|p| p[..3] != [255, 255, 255]), "{name} page {page}: something was drawn");
        }
    }
}

const MEDIA: &str = "/MediaBox [0 0 612 792]";

fn info_case(entries: &str) -> PageBox {
    let doc = open(simple(&[PageSpec::new(entries, "")])).unwrap();
    doc.0.pages()[0]
}

#[test]
fn page_boxes_for_rotation_and_crop() {
    let cases: [(&str, [f64; 6], (f64, f64), u16); 5] = [
        ("", [1.0, 0.0, 0.0, -1.0, 0.0, 792.0], (612.0, 792.0), 0),
        ("/Rotate 90", [0.0, 1.0, 1.0, 0.0, 0.0, 0.0], (792.0, 612.0), 90),
        ("/Rotate 180", [-1.0, 0.0, 0.0, 1.0, 612.0, 0.0], (612.0, 792.0), 180),
        ("/Rotate 270", [0.0, -1.0, -1.0, 0.0, 792.0, 612.0], (792.0, 612.0), 270),
        ("/Rotate -90", [0.0, -1.0, -1.0, 0.0, 792.0, 612.0], (792.0, 612.0), 270),
    ];
    let transform = |info: &PageBox| {
        let t = info.to_display;
        [t.a, t.b, t.c, t.d, t.tx, t.ty].map(|v| v + 0.0)
    };
    for (entries, to_display, size, rotation) in cases {
        let info = info_case(&format!("{MEDIA} {entries}"));
        assert_eq!(transform(&info), to_display, "{entries}");
        assert_eq!((info.width, info.height), size, "{entries}");
        assert_eq!(info.rotation, rotation, "{entries}");
        assert_eq!((info.crop.x0, info.crop.y0, info.crop.x1, info.crop.y1), (0.0, 0.0, 612.0, 792.0));
    }
    // 02's measured case: crop [50 100 400 600] on media [-100 -50 512 742], Rotate 90.
    let info = info_case("/MediaBox [-100 -50 512 742] /CropBox [50 100 400 600] /Rotate 90");
    assert_eq!(transform(&info), [0.0, 1.0, 1.0, 0.0, -100.0, -50.0]);
    assert_eq!((info.width, info.height), (500.0, 350.0));
    assert_eq!((info.crop.x0, info.crop.y0, info.crop.x1, info.crop.y1), (50.0, 100.0, 400.0, 600.0));
    // Crop is intersected with the media box.
    let info = info_case("/MediaBox [0 0 300 300] /CropBox [-50 100 200 500]");
    assert_eq!((info.crop.x0, info.crop.y0, info.crop.x1, info.crop.y1), (0.0, 100.0, 200.0, 300.0));
    assert_eq!((info.width, info.height), (200.0, 200.0));
    // A page without area is A4.
    let info = info_case("/MediaBox [10 10 10 510]");
    assert!((info.width - 595.2756).abs() < 0.001 && (info.height - 841.8898).abs() < 0.001, "{info:?}");
}

#[test]
fn rotated_pages_render_where_the_transform_says() {
    // A black square at user (0,0)-(50,50): bottom-left of the unrotated page. With /Rotate 90
    // the display transform maps it to the top-left corner.
    let doc = open(simple(&[PageSpec::new(&format!("{MEDIA} /Rotate 90"), "0 g 0 0 50 50 re f")])).unwrap();
    let w = doc.worker();
    let (fw, fh, buf) = w.render_page(&doc, 0, 1.0, 0);
    assert_eq!((fw, fh), (792, 612));
    let px = |x: u32, y: u32| buf[((y * fw + x) * 4) as usize];
    assert_eq!(px(10, 10), 0);
    assert_eq!(px(fw - 10, fh - 10), 255);
    assert_eq!(px(60, 10), 255);
}

#[test]
fn guards_reject_bad_tiles_and_leave_paper() {
    let doc = open(fetched("tracemonkey")).unwrap();
    let w = doc.worker();
    let bad = [
        tile(0, 0, 0.0, 0.0, 0.0, 16, 16),
        tile(0, 0, f64::NAN, 0.0, 0.0, 16, 16),
        tile(0, 0, f64::INFINITY, 0.0, 0.0, 16, 16),
        tile(0, 0, 257.0, 0.0, 0.0, 16, 16),
        tile(0, 0, -1.0, 0.0, 0.0, 16, 16),
        tile(0, 0, 1.0, f64::NAN, 0.0, 16, 16),
        tile(0, 0, 1.0, 0.0, 0.0, 0, 16),
        tile(0, 0, 1.0, 0.0, 0.0, 9000, 1),
        tile(0, 0, 1.0, 0.0, 0.0, 1, 9000),
    ];
    for t in bad {
        let (rc, buf) = w.render(t);
        assert!(matches!(rc, Err(CoreError::Failed { .. })), "{t:?}");
        assert!(buf.iter().all(|&b| b == 255), "{t:?}: buffer is white");
    }
    // The highest scale is drawn (a 16 × level of a large render base).
    let (rc, buf) = w.render(tile(0, 0, 256.0, 30000.0, 40000.0, 16, 16));
    assert_eq!(rc, OK);
    assert!(buf.iter().any(|&b| b != 7), "the tile is written");
    let (rc, buf) = w.render(tile(0, RENDER_NIGHT, f64::NAN, 0.0, 0.0, 8, 8));
    assert!(matches!(rc, Err(CoreError::Failed { .. })));
    assert!(buf.chunks(4).all(|p| p == [25, 25, 25, 255]), "night paper on error");
    let (rc, buf) = w.render(tile(14, 0, 1.0, 0.0, 0.0, 8, 8));
    assert_eq!(rc, Err(CoreError::PageRange));
    assert!(buf.iter().all(|&b| b == 255));
    // A buffer shorter or longer than the tile.
    let t = tile(0, 0, 1.0, 0.0, 0.0, 16, 16);
    for len in [15 * 16 * 4, 16 * 16 * 4 + 4] {
        let mut wrong = vec![0u8; len];
        assert!(matches!(w.0.borrow_mut().render(&t, &mut wrong), Err(CoreError::Failed { .. })));
        assert!(wrong.iter().all(|&b| b == 255));
    }
    // Still usable.
    assert_eq!(w.render(tile(0, 0, 1.0, 0.0, 0.0, 16, 16)).0, OK);
}

#[test]
fn no_hairline_at_fractional_scales_in_night_mode() {
    let doc = open(simple(&[PageSpec::new(MEDIA, "")])).unwrap();
    let w = doc.worker();
    let scale = 0.3334;
    let (fw, fh) = ((612.0 * scale as f64).ceil() as u32, (792.0 * scale as f64).ceil() as u32);
    let (rc, buf) = w.render(tile(0, RENDER_NIGHT, scale, 0.0, 0.0, fw, fh));
    assert_eq!(rc, OK);
    let px = |x: u32, y: u32| &buf[((y * fw + x) * 4) as usize..((y * fw + x) * 4 + 4) as usize];
    for x in 0..fw {
        assert_eq!(px(x, 0), [25, 25, 25, 255]);
        assert_eq!(px(x, fh - 1), [25, 25, 25, 255]);
    }
    for y in 0..fh {
        assert_eq!(px(0, y), [25, 25, 25, 255]);
        assert_eq!(px(fw - 1, y), [25, 25, 25, 255]);
    }
}

#[test]
fn night_render_is_the_night_transform_of_the_day_render() {
    let doc = open(fetched("tracemonkey")).unwrap();
    let w = doc.worker();
    let (_, _, mut day) = w.render_page(&doc, 0, 1.0, 0);
    let (_, _, night_buf) = w.render_page(&doc, 0, 1.0, RENDER_NIGHT);
    night::apply_exact(&mut day);
    assert!(max_diff(&day, &night_buf) <= 1);
}

#[test]
fn annotations_render_unless_asked_not_to() {
    // A Square annotation whose appearance stream paints its whole rect black.
    let mut b = PdfBuilder::new();
    let catalog = b.reserve();
    let tree = b.reserve();
    let ap = b.stream("/Type /XObject /Subtype /Form /BBox [0 0 100 100]", b"0 g 0 0 100 100 re f");
    let annot = b.add(format!("<< /Type /Annot /Subtype /Square /Rect [100 100 200 200] /AP << /N {ap} 0 R >> >>"));
    let contents = b.stream("", b"");
    let page = b.add(format!(
        "<< /Type /Page /Parent {tree} 0 R {MEDIA} /Contents {contents} 0 R /Annots [{annot} 0 R] >>"
    ));
    b.set(tree, format!("<< /Type /Pages /Kids [{page} 0 R] /Count 1 >>"));
    b.set(catalog, format!("<< /Type /Catalog /Pages {tree} 0 R >>"));
    let doc = open(b.finish(catalog, "")).unwrap();
    let w = doc.worker();
    // Display y of user y 150 is 792 - 150 = 642.
    let at = |flags| {
        let (rc, buf) = w.render(tile(0, flags, 1.0, 150.0, 642.0, 1, 1));
        assert_eq!(rc, OK);
        buf[0]
    };
    assert_eq!(at(0), 0);
    assert_eq!(at(RENDER_NO_ANNOTATIONS), 255);
}

#[test]
fn night_lut_and_references() {
    let lut = night::gray_lut();
    for v in 0..=255u8 {
        assert_eq!(lut[v as usize], (v as i32 - 230).unsigned_abs() as u8, "gray {v}");
    }
    // White → 25, black → 230, red → CoreGraphics' [240, 86, 86] ± 1; through both the
    // 8-pixel path and the remainder path.
    for n in [1usize, 8, 9, 17] {
        let mut px: Vec<u8> = [[255u8, 255, 255, 255], [0, 0, 0, 255], [255, 51, 51, 255]]
            .iter()
            .cycle()
            .take(n * 3)
            .flatten()
            .copied()
            .collect();
        night::apply_hybrid(&mut px);
        for (i, p) in px.chunks(4).enumerate() {
            match i % 3 {
                0 => assert_eq!(p, [25, 25, 25, 255]),
                1 => assert_eq!(p, [230, 230, 230, 255]),
                _ => {
                    for (got, want) in p[..3].iter().zip([240u8, 86, 86]) {
                        assert!(got.abs_diff(want) <= 1, "red → {p:?}");
                    }
                    assert_eq!(p[3], 255);
                }
            }
        }
    }
}

#[test]
fn night_hybrid_is_within_one_of_exact() {
    let mut rng = Rng(0x9E37_79B9_7F4A_7C15);
    let mut px: Vec<u8> = (0..1_000_003 * 4).map(|i| if i % 4 == 3 { 255 } else { rng.next() as u8 }).collect();
    // Some all-gray chunks for the lookup-table path.
    for p in px[..4096].chunks_mut(4) {
        p[1] = p[0];
        p[2] = p[0];
    }
    let mut exact = px.clone();
    night::apply_exact(&mut exact);
    night::apply_hybrid(&mut px);
    assert!(max_diff(&px, &exact) <= 1);
}
