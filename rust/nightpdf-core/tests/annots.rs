//! Fallback appearances for annotations without `/AP` (src/annots.rs), on generated pages.

mod support;

use nightpdf_core::*;
use support::pdf::{PageSpec, PdfBuilder, simple};
use support::*;

const H: f64 = 792.0;

/// One letter page per entry: page content and its `/Annots` array (direct dictionaries).
fn render_pages(pages: &[(&str, &str)], flags: u32) -> Vec<Vec<u8>> {
    let specs: Vec<PageSpec> = pages.iter().map(|(content, annots)| PageSpec::new(&format!("/Annots [{annots}]"), content)).collect();
    let doc = open(simple(&specs)).unwrap();
    let w = doc.worker();
    (0..specs.len() as u32).map(|p| w.render_page(&doc, p, 1.0, flags).2).collect()
}

fn render(content: &str, annots: &str) -> Vec<u8> {
    render_pages(&[(content, annots)], 0).remove(0)
}

/// RGB of the pixel at user-space (x, y) of a page rendered at 1×.
fn px(buf: &[u8], x: f64, y: f64) -> [u8; 3] {
    let (col, row) = (x.floor() as usize, (H - y).floor() as usize);
    let i = (row * 612 + col) * 4;
    [buf[i], buf[i + 1], buf[i + 2]]
}

fn is_white(p: [u8; 3]) -> bool {
    p.iter().all(|&c| c >= 250)
}

fn near(p: [u8; 3], q: [u8; 3]) -> bool {
    p.iter().zip(q).all(|(a, b)| a.abs_diff(b) <= 8)
}

fn ink_in(buf: &[u8], x0: f64, y0: f64, x1: f64, y1: f64) -> usize {
    let mut n = 0;
    let mut y = y0;
    while y < y1 {
        let mut x = x0;
        while x < x1 {
            if !is_white(px(buf, x, y)) {
                n += 1;
            }
            x += 1.0;
        }
        y += 1.0;
    }
    n
}

#[test]
fn highlight_multiplies_over_the_text() {
    // Acrobat's corner order (tl, tr, bl, br) and the spec's (counter-clockwise from bl).
    for quad in ["100 700 300 700 100 680 300 680", "100 680 300 680 300 700 100 700"] {
        let buf = render(
            "0 g 100 680 50 20 re f",
            &format!("<< /Type /Annot /Subtype /Highlight /Rect [100 680 300 700] /QuadPoints [{quad}] /C [1 1 0] >>"),
        );
        assert!(near(px(&buf, 200.5, 690.5), [255, 255, 0]), "{quad}: {:?}", px(&buf, 200.5, 690.5));
        // Black under yellow stays black.
        assert!(near(px(&buf, 120.5, 690.5), [0, 0, 0]));
        assert!(is_white(px(&buf, 200.5, 670.5)));
        assert!(is_white(px(&buf, 310.5, 690.5)));
    }
    // No /C: yellow.
    let buf = render("", "<< /Subtype /Highlight /Rect [100 680 300 700] /QuadPoints [100 700 300 700 100 680 300 680] >>");
    assert!(near(px(&buf, 200.5, 690.5), [255, 255, 0]));
}

#[test]
fn underline_strikeout_and_squiggly_follow_the_quad() {
    // Quads 28 pt high from y = 586: lines 2 pt thick, the underline centred 4 pt up, the
    // strike-out 14 pt up; the squiggle between the bottom and 4 pt up.
    let quad = "/QuadPoints [100 614 300 614 100 586 300 586] /Rect [100 586 300 614] /C [1 0 0]";
    let under = render("", &format!("<< /Subtype /Underline {quad} >>"));
    assert!(near(px(&under, 200.5, 589.5), [255, 0, 0]), "{:?}", px(&under, 200.5, 589.5));
    assert_eq!(ink_in(&under, 100.0, 592.0, 300.0, 614.0), 0);
    let strike = render("", &format!("<< /Subtype /StrikeOut {quad} >>"));
    assert!(near(px(&strike, 200.5, 599.5), [255, 0, 0]), "{:?}", px(&strike, 200.5, 599.5));
    assert_eq!(ink_in(&strike, 100.0, 586.0, 300.0, 598.0), 0);
    let squiggly = render("", &format!("<< /Subtype /Squiggly {quad} >>"));
    assert!(ink_in(&squiggly, 100.0, 585.0, 300.0, 591.0) > 100);
    assert_eq!(ink_in(&squiggly, 100.0, 592.0, 300.0, 614.0), 0);
    // Text rotated by 90°: the underline runs vertically, 2 pt right of the quad's bottom edge.
    let rotated = render("", "<< /Subtype /Underline /QuadPoints [400 100 400 300 386 100 386 300] /C [0 0 1] >>");
    assert!(ink_in(&rotated, 386.0, 150.0, 390.0, 250.0) > 50, "rotated underline");
    assert_eq!(ink_in(&rotated, 391.0, 150.0, 400.0, 250.0), 0);
}

#[test]
fn ink_lines_and_polygons_are_stroked() {
    let buf = render(
        "",
        "<< /Subtype /Ink /Rect [90 390 310 460] /InkList [[100 400 300 450] [100 300]] /BS << /W 4 >> /C [1 0 0] >> \
         << /Subtype /Line /Rect [340 190 560 210] /L [350 200 550 200] /Border [0 0 3] >> \
         << /Subtype /Polygon /Rect [100 100 300 250] /Vertices [100 100 300 100 200 250] /IC [0 1 0] /C [0 0 1] /BS << /W 4 >> >> \
         << /Subtype /PolyLine /Rect [350 50 550 150] /Vertices [350 50 450 150 550 50] /C [0 0 0] /BS << /W 2 >> >>",
    );
    assert!(near(px(&buf, 200.5, 425.5), [255, 0, 0]), "ink {:?}", px(&buf, 200.5, 425.5));
    assert!(near(px(&buf, 100.5, 300.5), [255, 0, 0]), "ink dot {:?}", px(&buf, 100.5, 300.5));
    assert!(near(px(&buf, 450.5, 200.5), [0, 0, 0]), "line {:?}", px(&buf, 450.5, 200.5));
    assert!(near(px(&buf, 200.5, 150.5), [0, 255, 0]), "polygon fill {:?}", px(&buf, 200.5, 150.5));
    assert!(near(px(&buf, 200.5, 99.5), [0, 0, 255]), "polygon edge {:?}", px(&buf, 200.5, 99.5));
    assert!(near(px(&buf, 450.5, 149.5), [0, 0, 0]), "polyline {:?}", px(&buf, 450.5, 149.5));
    assert!(is_white(px(&buf, 450.5, 60.5)), "a polyline is not filled");
    assert!(is_white(px(&buf, 200.5, 350.5)));
}

#[test]
fn squares_and_circles_fill_and_stroke() {
    let buf = render(
        "",
        "<< /Subtype /Square /Rect [100 200 200 300] /BS << /W 4 >> /C [0 0 1] /IC [0 1 0] >> \
         << /Subtype /Circle /Rect [300 200 400 300] /BS << /W 4 >> /C [1 0 0] /IC [1 1 0] >> \
         << /Subtype /Square /Rect [450 200 550 300] /RD [10 10 10 10] /C [0 0 0] >>",
    );
    assert!(near(px(&buf, 150.5, 250.5), [0, 255, 0]));
    assert!(near(px(&buf, 101.5, 250.5), [0, 0, 255]), "{:?}", px(&buf, 101.5, 250.5));
    assert!(near(px(&buf, 350.5, 250.5), [255, 255, 0]));
    assert!(near(px(&buf, 301.5, 250.5), [255, 0, 0]), "{:?}", px(&buf, 301.5, 250.5));
    assert!(is_white(px(&buf, 302.5, 202.5)), "the circle leaves the corners");
    // /RD insets the square: no fill without /IC, edge 10 pt inside the rect.
    assert!(near(px(&buf, 460.5, 250.5), [0, 0, 0]), "{:?}", px(&buf, 460.5, 250.5));
    assert!(is_white(px(&buf, 452.5, 250.5)));
    assert!(is_white(px(&buf, 500.5, 250.5)));
}

#[test]
fn link_borders_only_when_asked_for() {
    let pages = render_pages(
        &[
            ("", "<< /Subtype /Link /Rect [100 100 300 150] /Border [0 0 2] /C [1 0 0] >>"),
            ("", "<< /Subtype /Link /Rect [100 100 300 150] /BS << /W 2 /S /D /D [6 3] >> /C [0 0 1] >>"),
            ("", "<< /Subtype /Link /Rect [100 100 300 150] /Border [0 0 0] /C [1 0 0] >>"),
            ("", "<< /Subtype /Link /Rect [100 100 300 150] /C [1 0 0] >>"),
        ],
        0,
    );
    assert!(near(px(&pages[0], 200.5, 100.5), [255, 0, 0]), "{:?}", px(&pages[0], 200.5, 100.5));
    assert!(is_white(px(&pages[0], 200.5, 125.5)));
    // Dashed: both blue and white along the bottom edge.
    let edge: Vec<[u8; 3]> = (100..300).map(|x| px(&pages[1], x as f64 + 0.5, 100.5)).collect();
    assert!(edge.iter().any(|&p| near(p, [0, 0, 255])) && edge.iter().any(|&p| is_white(p)));
    for page in &pages[2..] {
        assert_eq!(ink_in(page, 90.0, 90.0, 310.0, 160.0), 0);
    }
}

#[test]
fn hidden_noview_appearance_and_no_annotations_draw_no_fallback() {
    let square = |extra: &str| format!("<< /Subtype /Square /Rect [100 100 200 200] /C [1 0 0] /IC [1 0 0] {extra} >>");
    let pages = render_pages(&[("", &square("/F 2")), ("", &square("/F 32")), ("", &square("/F 4"))], 0);
    assert_eq!(ink_in(&pages[0], 90.0, 90.0, 210.0, 210.0), 0, "Hidden");
    assert_eq!(ink_in(&pages[1], 90.0, 90.0, 210.0, 210.0), 0, "NoView");
    assert!(near(px(&pages[2], 150.5, 150.5), [255, 0, 0]), "Print only is still shown");
    let off = render_pages(&[("", &square(""))], NPC_RENDER_NO_ANNOTATIONS);
    assert_eq!(ink_in(&off[0], 90.0, 90.0, 210.0, 210.0), 0, "NO_ANNOTATIONS");

    // With an appearance stream, hayro draws that (blue) and the fallback (red) stays out.
    let mut b = PdfBuilder::new();
    let catalog = b.reserve();
    let tree = b.reserve();
    let ap = b.stream("/Type /XObject /Subtype /Form /BBox [0 0 100 100]", b"0 0 1 rg 0 0 100 100 re f");
    let content = b.stream("", b"");
    let annot = square(&format!("/AP << /N {ap} 0 R >>"));
    let page = b.add(format!("<< /Type /Page /Parent {tree} 0 R /MediaBox [0 0 612 792] /Contents {content} 0 R /Annots [{annot}] >>"));
    b.set(tree, format!("<< /Type /Pages /Kids [{page} 0 R] /Count 1 >>"));
    b.set(catalog, format!("<< /Type /Catalog /Pages {tree} 0 R >>"));
    let doc = open(b.finish(catalog, "")).unwrap();
    let (_, _, buf) = doc.worker().render_page(&doc, 0, 1.0, 0);
    assert!(near(px(&buf, 150.5, 150.5), [0, 0, 255]), "{:?}", px(&buf, 150.5, 150.5));
    assert!(near(px(&buf, 100.5, 150.5), [0, 0, 255]), "no red border: {:?}", px(&buf, 100.5, 150.5));
}

#[test]
fn opacity_and_colour_spaces() {
    let buf = render(
        "",
        "<< /Subtype /Square /Rect [100 100 200 200] /IC [0] /C [] /CA 0.5 >> \
         << /Subtype /Square /Rect [300 100 400 200] /IC [0 1 0 0] /C [] >> \
         << /Subtype /Square /Rect [450 100 550 200] /IC [0.5] /C [] /CA 0 >>",
    );
    assert!(near(px(&buf, 150.5, 150.5), [128, 128, 128]), "{:?}", px(&buf, 150.5, 150.5));
    // /C [] means no border at all.
    assert!(near(px(&buf, 100.5, 150.5), [128, 128, 128]));
    assert!(near(px(&buf, 350.5, 150.5), [255, 0, 255]), "CMYK magenta {:?}", px(&buf, 350.5, 150.5));
    assert_eq!(ink_in(&buf, 445.0, 95.0, 555.0, 205.0), 0, "fully transparent");
}

#[test]
fn malformed_annotations_render_without_panics() {
    let annots = "<< /Subtype /Ink /InkList [[99999999999 99999999999 -99999999999 5 7] [] [(x) 3 4]] /BS << /W 999999999 >> >> \
         << /Subtype /Highlight /QuadPoints [1 2 3 4 5 6 7] /C [(red)] >> \
         << /Subtype /Underline /QuadPoints [100 100 100 100 100 100 100 100] >> \
         << /Subtype /Squiggly /QuadPoints [0 0 1000000000 0 0 0.000000001 1000000000 0.000000001] >> \
         << /Subtype /Square /Rect [0 0 0 0] /BS << /W -3 /S /D /D [0 0] >> >> \
         << /Subtype /Circle /Rect [10 10 20 20] /BS << /W 50 >> >> \
         << /Subtype /Polygon /Vertices [] >> << /Subtype /Line /L [1 2 3] >> \
         << /Subtype /Link /Rect [1 2 3] /Border [0 0 (w) [-1 2]] >> << /Subtype /Square /Rect 5 >> 7 null";
    let doc = open(simple(&[PageSpec::new(&format!("/Annots [{annots}]"), "")])).unwrap();
    let w = doc.worker();
    for scale in [0.25, 1.0, 4.0] {
        let info = doc.infos()[0];
        let (pw, ph) = ((info.width * scale).ceil() as u32, (info.height * scale).ceil() as u32);
        let (rc, _) = w.render(tile(0, 0, scale, 0.0, 0.0, pw, ph));
        assert_eq!(rc, NPC_OK, "scale {scale}");
    }
}

#[test]
fn tiny_dashes_are_drawn_solid_and_stay_cheap() {
    // Unguarded, kurbo cuts each border into millions of dashes on every tile (GBs, seconds).
    let cases = [
        // Dash period under 0.1 device px.
        "<< /Subtype /Square /Rect [-2000 -2000 3000 3000] /BS << /W 1 /S /D /D [0.001] >> /C [1 0 0] >>",
        "<< /Subtype /Link /Rect [0 0 612 792] /Border [0 0 1 [0.0001]] /C [1 0 0] >>",
        // Visible period, but too many dashes along the path.
        "<< /Subtype /Square /Rect [-1000000 -1000000 1000000 1000000] /BS << /W 1 /S /D /D [0.5] >> /C [1 0 0] >>",
    ];
    for annot in cases {
        let doc = open(simple(&[PageSpec::new(&format!("/Annots [{annot}]"), "")])).unwrap();
        let w = doc.worker();
        for scale in [1.0, 4.0] {
            let start = std::time::Instant::now();
            let (rc, _) = w.render(tile(0, 0, scale, 0.0, 0.0, 512, 512));
            assert_eq!(rc, NPC_OK);
            assert!(start.elapsed().as_millis() < 300, "{annot} at {scale}x: {:?}", start.elapsed());
        }
    }
    // Drawn solid: the bottom edge of the link is red all along.
    let buf = render("", "<< /Subtype /Link /Rect [100 100 300 150] /Border [0 0 2 [0.001]] /C [1 0 0] >>");
    assert!((101..299).all(|x| near(px(&buf, x as f64 + 0.5, 100.5), [255, 0, 0])));
}

#[test]
fn hairline_borders_stay_one_pixel_wide() {
    // 0.1 pt at 1× would be a faint 10 % line; like hayro's own strokes it widens to 1 px.
    let buf = render("", "<< /Subtype /Line /L [100 200.5 300 200.5] /BS << /W 0.1 >> /C [1 0 0] >>");
    assert!(near(px(&buf, 200.5, 200.5), [255, 0, 0]), "{:?}", px(&buf, 200.5, 200.5));
}

#[test]
fn negative_flags_are_ignored_like_hayro_does() {
    let buf = render("", "<< /Subtype /Square /Rect [100 100 200 200] /IC [1 0 0] /C [] /F -2 >>");
    assert!(near(px(&buf, 150.5, 150.5), [255, 0, 0]));
}
