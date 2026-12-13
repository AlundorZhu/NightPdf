//! The UniFFI API (src/api.rs), called the way the generated Swift calls it.

mod api_support;
mod support;

use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::Duration;

use api_support::*;
use nightpdf_core::api::*;
use nightpdf_core::pool::{Lane, pool};
use nightpdf_core::testing;
use support::pdf::{PageSpec, PdfBuilder, simple, text_content};

/// sample.pdf's page 0 links: rect, then (target page, left, top) or a URL.
const SAMPLE_PAGE0_LINKS: [([f64; 4], Result<(u32, f64, f64), &str>); 12] = [
    ([71.00, 538.75, 158.53, 548.32], Ok((1, 72.000, 720.000))),
    ([87.37, 523.08, 171.30, 534.77], Ok((1, 72.000, 301.474))),
    ([87.37, 511.66, 166.57, 521.10], Ok((2, 72.000, 393.572))),
    ([71.00, 487.20, 132.46, 496.76], Ok((3, 72.000, 582.087))),
    ([87.37, 473.65, 147.69, 483.22], Ok((4, 72.000, 637.458))),
    ([71.00, 447.07, 129.85, 458.76], Ok((5, 72.000, 720.000))),
    ([71.00, 424.73, 149.37, 434.30], Ok((6, 72.000, 514.341))),
    ([212.93, 409.06, 220.38, 420.75], Ok((5, 72.000, 720.000))),
    ([261.68, 409.06, 269.13, 420.75], Ok((5, 220.530, 605.499))),
    ([431.78, 409.06, 439.23, 420.75], Ok((6, 72.000, 514.341))),
    ([485.65, 409.06, 541.00, 420.75], Err("https://www.apple.com")),
    ([71.00, 397.63, 90.88, 407.20], Err("https://www.apple.com")),
];

#[test]
fn open_reports_each_failure() {
    assert_eq!(open(b"not a pdf at all".to_vec()).err(), Some(CoreError::Invalid));
    assert_eq!(open(Vec::new()).err(), Some(CoreError::Invalid));
    assert_eq!(open(fixture("enc-user-aes128.pdf")).err(), Some(CoreError::PasswordRequired));
    let mut b = PdfBuilder::new();
    let catalog = b.reserve();
    let tree = b.add("<< /Type /Pages /Kids [] /Count 0 >>");
    b.set(catalog, format!("<< /Type /Catalog /Pages {tree} 0 R >>"));
    assert_eq!(open(b.finish(catalog, "")).err(), Some(CoreError::NoPages));
}

#[test]
fn every_failed_open_releases_the_bytes() {
    for bytes in [b"not a pdf at all".to_vec(), Vec::new(), fixture("enc-user-aes128.pdf")] {
        let (doc, released) = open_tracked(bytes);
        assert!(doc.is_err());
        assert!(released.load(Ordering::SeqCst));
    }
}

#[test]
fn pages_carry_the_crop_box_in_full_precision_and_the_rotation() {
    let doc = open(simple(&[
        PageSpec::new("/MediaBox [0 0 300 400] /CropBox [10.125 20.5 290.0625 380.25] /Rotate 90", ""),
        PageSpec::new("/Rotate -90", ""),
        PageSpec::new("/MediaBox [0 0 200 100] /CropBox [-50 -50 500 500] /Rotate 540", ""),
    ]))
    .unwrap();
    assert_eq!(doc.page_count(), 3);
    assert_eq!(
        doc.pages(),
        [
            PageBox { crop: Rect { x0: 10.125, y0: 20.5, x1: 290.0625, y1: 380.25 }, rotation: 90 },
            PageBox { crop: Rect { x0: 0.0, y0: 0.0, x1: 612.0, y1: 792.0 }, rotation: 270 },
            PageBox { crop: Rect { x0: 0.0, y0: 0.0, x1: 200.0, y1: 100.0 }, rotation: 180 },
        ]
    );
}

#[test]
fn permissions_follow_the_security_handler() {
    let plain = open(sample()).unwrap().permissions();
    assert_eq!(plain, Permissions { encrypted: false, can_copy: true, can_print: true });
    // CoreGraphics, owner password only, copying not allowed (/P -532).
    let locked = open(fixture("enc-owner-nocopy.pdf")).unwrap();
    assert_eq!(locked.permissions(), Permissions { encrypted: true, can_copy: false, can_print: true });
    assert_eq!(locked.text_blocking(0).unwrap().string(), "No copy");
    // qpdf, owner password only, /P -4: everything allowed, and it opens without a password.
    let owner_only = open(fixture("enc-owner-only-aes128.pdf")).unwrap();
    assert_eq!(owner_only.permissions(), Permissions { encrypted: true, can_copy: true, can_print: true });
    assert!(owner_only.page_count() > 0);
    assert!(!owner_only.text_blocking(0).unwrap().string().is_empty(), "decrypted text");
}

#[test]
fn links_arrive_resolved() {
    let doc = open(sample()).unwrap();
    let links = doc.links(0).unwrap();
    assert_eq!(links.len(), SAMPLE_PAGE0_LINKS.len());
    for (link, (rect, target)) in links.iter().zip(SAMPLE_PAGE0_LINKS) {
        let r = link.rect;
        for (got, want) in [r.x0, r.y0, r.x1, r.y1].into_iter().zip(rect) {
            assert!((got - want).abs() <= 0.1, "{link:?} vs {rect:?}");
        }
        assert!(link.quads.is_empty());
        match (target, &link.action) {
            (Ok((page, left, top)), Action::GoTo { destination }) => {
                assert_eq!(destination.page, page);
                assert!((destination.left.unwrap() - left).abs() < 0.01, "{destination:?}");
                assert!((destination.top.unwrap() - top).abs() < 0.01, "{destination:?}");
            }
            (Err(uri), Action::Uri { uri: got }) => assert_eq!(got, uri),
            (want, got) => panic!("{got:?}, expected {want:?}"),
        }
    }
    assert!(doc.links(3).unwrap().is_empty());
    assert_eq!(doc.links(doc.page_count()), Err(CoreError::PageRange));
    assert_eq!(doc.links(u32::MAX), Err(CoreError::PageRange));
}

#[test]
fn link_quads_named_actions_and_unsupported_actions() {
    let annots = [
        "/Rect [72 620 300 650] /QuadPoints [72 650 300 650 72 640 300 640] /A << /S /Named /N /PrevPage >>",
        "/Rect [0 0 10 10] /A << /S /Named /N /FirstPage >>",
        "/Rect [0 0 10 10] /A << /S /Named /N /Weird >>",
        "/Rect [0 0 10 10] /A << /S /JavaScript /JS (app.alert(1)) >>",
        "/Rect [0 0 10 10] /Dest [99 /Fit]",
    ];
    let mut b = PdfBuilder::new();
    let catalog = b.reserve();
    let tree = b.reserve();
    let page = b.reserve();
    let ids: Vec<String> =
        annots.iter().map(|a| format!("{} 0 R", b.add(format!("<< /Type /Annot /Subtype /Link {a} >>")))).collect();
    b.set(page, format!("<< /Type /Page /Parent {tree} 0 R /MediaBox [0 0 612 792] /Annots [{}] >>", ids.join(" ")));
    b.set(tree, format!("<< /Type /Pages /Kids [{page} 0 R] /Count 1 >>"));
    b.set(catalog, format!("<< /Type /Catalog /Pages {tree} 0 R >>"));
    let links = open(b.finish(catalog, "")).unwrap().links(0).unwrap();
    let actions: Vec<Action> = links.iter().map(|l| l.action.clone()).collect();
    assert_eq!(
        actions,
        [
            Action::Named { action: NamedAction::Previous },
            Action::Named { action: NamedAction::First },
            Action::Unsupported,
            Action::Unsupported,
            Action::Unsupported,
        ]
    );
    assert_eq!(links[0].quads.len(), 1);
    let q = links[0].quads[0];
    assert_eq!((q.x0, q.y0, q.x2, q.y2), (72.0, 640.0, 300.0, 650.0));
}

#[test]
fn outline_is_a_tree() {
    let doc = open(sample()).unwrap();
    let outline = doc.outline().unwrap();
    let shape: Vec<(&str, Vec<&str>)> = outline
        .iter()
        .map(|item| {
            (item.title.as_deref().unwrap(), item.children.iter().map(|c| c.title.as_deref().unwrap()).collect())
        })
        .collect();
    assert_eq!(
        shape,
        [
            ("Introduction", vec!["Background", "Motivation"]),
            ("Method", vec!["Details"]),
            ("Figures", vec![]),
            ("Conclusion", vec![]),
        ]
    );
    let Action::GoTo { destination } = outline[0].children[1].action else { panic!() };
    assert_eq!(destination.page, 2);
    assert!((destination.top.unwrap() - 393.572).abs() < 0.01);
    assert!(open(simple(&[PageSpec::new("", "")])).unwrap().outline().unwrap().is_empty());
}

#[test]
fn outline_keeps_untitled_entries_and_nesting() {
    // A with a child and a grandchild, an untitled entry, then B.
    let mut b = PdfBuilder::new();
    let catalog = b.reserve();
    let tree = b.reserve();
    let page = b.reserve();
    let outlines = b.reserve();
    let [a, mid, deep, untitled, last] = [(); 5].map(|_| b.reserve());
    b.set(page, format!("<< /Type /Page /Parent {tree} 0 R /MediaBox [0 0 612 792] >>"));
    b.set(tree, format!("<< /Type /Pages /Kids [{page} 0 R] /Count 1 >>"));
    b.set(a, format!("<< /Title (A) /Parent {outlines} 0 R /First {mid} 0 R /Next {untitled} 0 R /Dest [{page} 0 R /Fit] >>"));
    b.set(mid, format!("<< /Title (A.1) /Parent {a} 0 R /First {deep} 0 R >>"));
    b.set(deep, format!("<< /Title (A.1.a) /Parent {mid} 0 R /A << /S /URI /URI (https://example.org) >> >>"));
    b.set(untitled, format!("<< /Parent {outlines} 0 R /Next {last} 0 R /A << /S /Named /N /LastPage >> >>"));
    b.set(last, format!("<< /Title (B) /Parent {outlines} 0 R >>"));
    b.set(outlines, format!("<< /Type /Outlines /First {a} 0 R /Last {last} 0 R >>"));
    b.set(catalog, format!("<< /Type /Catalog /Pages {tree} 0 R /Outlines {outlines} 0 R >>"));
    let outline = open(b.finish(catalog, "")).unwrap().outline().unwrap();
    assert_eq!(outline.len(), 3);
    assert_eq!(outline[0].title.as_deref(), Some("A"));
    assert!(matches!(outline[0].action, Action::GoTo { destination: Destination { page: 0, left: None, top: None } }));
    let deep = &outline[0].children[0].children[0];
    assert_eq!(deep.title.as_deref(), Some("A.1.a"));
    assert_eq!(deep.action, Action::Uri { uri: "https://example.org".into() });
    assert_eq!(outline[1].title, None);
    assert_eq!(outline[1].action, Action::Named { action: NamedAction::Last });
    assert_eq!(outline[2].title.as_deref(), Some("B"));
    assert_eq!(outline[2].action, Action::Unsupported);
}

#[test]
fn text_async_and_blocking_agree() {
    let doc = open(sample()).unwrap();
    for page in 0..doc.page_count() {
        let blocking = doc.text_blocking(page).unwrap();
        let token = CancelToken::new();
        let lane = if page % 2 == 0 { Lane::Interactive } else { Lane::Search };
        let awaited = block_on(doc.text(page, lane, Some(token.clone()))).unwrap();
        assert!(!token.is_cancelled());
        assert_eq!(blocking.page(), page);
        assert_eq!(awaited.page(), page);
        assert_eq!(blocking.string(), awaited.string());
        let text = blocking.string();
        assert_eq!(blocking.quads(0, text.encode_utf16().count() as u32), awaited.quads(0, u32::MAX));
    }
    assert!(doc.text_blocking(0).unwrap().string().starts_with("NightPdf Sample Document"));
    assert_eq!(doc.text_blocking(doc.page_count()).err(), Some(CoreError::PageRange));
    assert_eq!(block_on(doc.text(u32::MAX, Lane::Search, None)).err(), Some(CoreError::PageRange));
}

/// Two lines of Helvetica 20, then invisible text inside the first line's box.
fn two_lines() -> Arc<PageText> {
    let content = [
        text_content(100.0, 700.0, 20.0, "Hello world"),
        text_content(100.0, 650.0, 20.0, "Second line"),
        "BT 3 Tr /F1 20 Tf 300 700 Td (hidden) Tj ET".to_string(),
    ]
    .join("\n");
    let doc = open(simple(&[PageSpec::new("", &content)])).unwrap();
    doc.text_blocking(0).unwrap()
}

fn units(s: &str) -> u32 {
    s.encode_utf16().count() as u32
}

#[test]
fn text_queries_answer_in_utf16_offsets() {
    let text = two_lines();
    let string = text.string();
    assert!(string.starts_with("Hello world\nSecond line"), "{string:?}");
    assert_eq!(text.word(7), TextRange { start: 6, end: 11 });
    assert_eq!(text.word(5), TextRange { start: 5, end: 6 });
    assert_eq!(text.line(14), TextRange { start: 12, end: 23 });
    let quads = text.quads(6, 11);
    assert_eq!(quads.len(), 1);
    let rects = text.line_rects(0, 23);
    assert_eq!(rects.len(), 2);
    assert!(rects[0].y0 > rects[1].y1, "{rects:?}");
    let q = quads[0];
    let (cx, cy) = ((q.x0 + q.x2) / 2.0, (q.y0 + q.y2) / 2.0);
    let hit = text.hit(cx, cy, false).unwrap();
    assert!((6..=11).contains(&hit), "{hit}");
    assert_eq!(text.hit(10.0, 10.0, false), None);
    assert_eq!(text.hit(10.0, 10.0, true), Some(12), "nearest is the start of the lower line");
    assert!(units(&string) >= 23);
}

#[test]
fn text_queries_clamp_hostile_input() {
    let text = two_lines();
    let len = units(&text.string());
    assert_eq!(text.word(u32::MAX), text.word(len));
    let last = text.word(len + 100);
    assert!(last.start < last.end && last.end == len, "the last word: {last:?}");
    assert_eq!(text.line(u32::MAX), text.line(len));
    assert!(text.quads(u32::MAX, 0).is_empty());
    assert!(text.quads(9, 3).is_empty());
    assert!(text.line_rects(9, 3).is_empty());
    assert_eq!(text.quads(0, u32::MAX), text.quads(0, len));
    assert_eq!(text.hit(f64::NAN, 0.0, true), None);
    assert_eq!(text.hit(0.0, f64::INFINITY, true), None);
    // Far but finite points still find the nearest character.
    assert!(text.hit(1e300, -1e300, true).is_some());
    assert!(text.hit(-1e300, 1e300, true).is_some());
    assert_eq!(text.hit(1e300, 1e300, false), None);
    let empty = open(simple(&[PageSpec::new("", "")])).unwrap().text_blocking(0).unwrap();
    assert_eq!(empty.string(), "");
    assert_eq!(empty.hit(1.0, 1.0, true), None);
    assert_eq!(empty.word(5), TextRange { start: 0, end: 0 });
    assert_eq!(empty.line(5), TextRange { start: 0, end: 0 });
    assert!(empty.quads(0, 5).is_empty());
    assert_eq!(empty.range_under(Rect { x0: 0.0, y0: 0.0, x1: 1e9, y1: 1e9 }, vec![]), None);
}

#[test]
fn range_under_counts_visible_characters_centred_on_the_link() {
    let text = two_lines();
    let world = text.line_rects(6, 11)[0];
    let around = Rect { x0: world.x0 - 1.0, y0: world.y0 - 1.0, x1: world.x1 + 1.0, y1: world.y1 + 1.0 };
    assert_eq!(text.range_under(around, vec![]), Some(TextRange { start: 6, end: 11 }));
    // Corners in any order.
    let flipped = Rect { x0: around.x1, y0: around.y1, x1: around.x0, y1: around.y0 };
    assert_eq!(text.range_under(flipped, vec![]), Some(TextRange { start: 6, end: 11 }));

    // The quads narrow the rectangle: only the first two letters of "world".
    let wo = text.line_rects(6, 8)[0];
    let quad = Quad {
        x0: wo.x0,
        y0: wo.y0 - 1.0,
        x1: wo.x1,
        y1: wo.y0 - 1.0,
        x2: wo.x1,
        y2: wo.y1 + 1.0,
        x3: wo.x0,
        y3: wo.y1 + 1.0,
    };
    assert_eq!(text.range_under(around, vec![quad]), Some(TextRange { start: 6, end: 8 }));
    let elsewhere = Quad { x0: 0.0, y0: 0.0, x1: 1.0, y1: 0.0, x2: 1.0, y2: 1.0, x3: 0.0, y3: 1.0 };
    assert_eq!(text.range_under(around, vec![elsewhere]), None);

    // Bottom and left edges count, top and right don't: a rectangle ending at the centre of
    // the "d" leaves it out; one starting there takes it in.
    let d = text.line_rects(10, 11)[0];
    let d_centre = (d.x0 + d.x1) / 2.0;
    let to_d = Rect { x1: d_centre, ..around };
    assert_eq!(text.range_under(to_d, vec![]), Some(TextRange { start: 6, end: 10 }));
    let from_d = Rect { x0: d_centre, ..around };
    assert_eq!(text.range_under(from_d, vec![]), Some(TextRange { start: 10, end: 11 }));

    // The line break after "world" sits on the d's right edge: never counted.
    let past_d = Rect { x0: d_centre + 0.01, ..around };
    assert_eq!(text.range_under(past_d, vec![]), None);

    // Invisible text never counts.
    let hidden = text.string().find("hidden").map(|i| units(&text.string()[..i])).unwrap();
    let hidden_box = text.line_rects(hidden, hidden + 6)[0];
    let over_hidden =
        Rect { x0: hidden_box.x0 - 1.0, y0: hidden_box.y0 - 1.0, x1: hidden_box.x1 + 1.0, y1: hidden_box.y1 + 1.0 };
    assert_eq!(text.range_under(over_hidden, vec![]), None);
}

#[test]
fn tiles_must_fit_the_limits_and_the_buffer() {
    let doc = open(sample()).unwrap();
    let failed = |r: Result<(), CoreError>| matches!(r, Err(CoreError::Failed { .. }));
    let mut small = vec![0u8; 15];
    assert!(failed(render_tile(doc.clone(), tile(0, 1.0, 0.0, 0.0, 2, 2), &mut small)));
    let mut large = vec![0u8; 17];
    assert!(failed(render_tile(doc.clone(), tile(0, 1.0, 0.0, 0.0, 2, 2), &mut large)));
    for bad in [
        tile(0, 1.0, 0.0, 0.0, 0, 2),
        tile(0, 1.0, 0.0, 0.0, 8193, 1),
        tile(0, 0.0, 0.0, 0.0, 2, 2),
        tile(0, f64::NAN, 0.0, 0.0, 2, 2),
        tile(0, 256.5, 0.0, 0.0, 2, 2),
        tile(0, 1.0, f64::INFINITY, 0.0, 2, 2),
    ] {
        let mut pixels = vec![0u8; (bad.width as usize * bad.height as usize * 4).min(1 << 20)];
        assert!(failed(render_tile(doc.clone(), bad, &mut pixels)), "{bad:?}");
        assert!(matches!(block_on(doc.thumbnail(bad, None)), Err(CoreError::Failed { .. })), "{bad:?}");
    }
    // The top scale the viewer asks for still renders.
    assert!(render(&doc, tile(0, 256.0, 100.0 * 256.0, 100.0 * 256.0, 16, 16)).is_ok());

    // A page out of range is reported, and the buffer holds paper.
    let mut pixels = vec![7u8; 4 * 4 * 4];
    assert_eq!(render_tile(doc.clone(), tile(9, 1.0, 0.0, 0.0, 4, 4), &mut pixels), Err(CoreError::PageRange));
    assert!(pixels.iter().all(|&v| v == 255));
    let mut night = Tile { night: true, ..tile(9, 1.0, 0.0, 0.0, 4, 4) };
    assert_eq!(render_tile(doc.clone(), night, &mut pixels), Err(CoreError::PageRange));
    assert_eq!(&pixels[..4], &[25, 25, 25, 255]);
    night.page = 0;
    assert_eq!(block_on(doc.thumbnail(Tile { page: 9, ..night }, None)), Err(CoreError::PageRange));
}

#[test]
fn thumbnails_and_tiles_render_the_same_pixels() {
    let doc = open(sample()).unwrap();
    for t in [tile(0, 0.5, 0.0, 0.0, 306, 396), Tile { night: true, ..tile(1, 2.0, 100.5, 200.25, 256, 128) }] {
        let drawn = render(&doc, t).unwrap();
        let thumbnail = block_on(doc.thumbnail(t, Some(CancelToken::new()))).unwrap();
        assert_eq!(drawn, thumbnail);
        assert!(drawn.chunks_exact(4).all(|p| p[3] == 255), "opaque");
        let paper = if t.night { 25 } else { 255 };
        assert_eq!(&drawn[..4], &[paper, paper, paper, 255], "the corner is paper");
        assert!(drawn.chunks_exact(4).any(|p| p[0] != paper), "something is drawn");
    }
}

#[test]
fn only_mac_screen_output_is_emboldened() {
    let doc = open(sample()).unwrap();
    let screen = tile(1, 2.0, 0.0, 0.0, 600, 600);
    let print = Tile { output: Output::Print, ..screen };
    let ink = |pixels: &[u8]| pixels.chunks_exact(4).map(|p| u64::from(255 - p[1])).sum::<u64>();
    let (on_screen, printed) = (ink(&render(&doc, screen).unwrap()), ink(&render(&doc, print).unwrap()));
    if cfg!(target_os = "macos") {
        assert!(on_screen as f64 > printed as f64 * 1.15, "screen {on_screen}, print {printed}");
    } else {
        assert_eq!(on_screen, printed);
    }
    let thumbnail = block_on(doc.thumbnail(print, None)).unwrap();
    assert_eq!(ink(&thumbnail), printed);
}

#[test]
fn throwing_exports_turn_panics_into_failed() {
    let result: Result<u32, CoreError> = testing::guarded(|| panic!("boom in an export"));
    assert_eq!(result, Err(CoreError::Failed { message: "boom in an export".into() }));
    assert_eq!(testing::guarded(|| Ok(5)), Ok(5));
    let answer: Vec<Quad> = testing::query(Vec::new(), || panic!("boom in a query"));
    assert!(answer.is_empty());
    // A panic on a pool thread fails that call only; the thread goes on.
    let failed = pool().run_blocking(Lane::Visible, |_| -> Result<(), CoreError> { panic!("boom on the pool") });
    assert_eq!(failed, Err(CoreError::Failed { message: "boom on the pool".into() }));
    let doc = open(sample()).unwrap();
    assert!(render(&doc, tile(0, 1.0, 0.0, 0.0, 64, 64)).is_ok());
}

#[test]
fn blocking_calls_are_refused_on_the_pool() {
    let doc = open(sample()).unwrap();
    let inner = doc.clone();
    let nested = pool().run_blocking(Lane::Visible, move |_| {
        Ok((inner.text_blocking(0).err(), render(&inner, tile(0, 1.0, 0.0, 0.0, 8, 8)).err()))
    });
    assert_eq!(nested, Ok((Some(CoreError::BlockingOnPool), Some(CoreError::BlockingOnPool))));
}

#[test]
fn the_bytes_live_as_long_as_the_document_and_its_workers() {
    let (doc, released) = open_tracked(sample());
    let doc = doc.unwrap();
    render(&doc, tile(0, 1.0, 0.0, 0.0, 64, 64)).unwrap();
    block_on(doc.thumbnail(tile(1, 0.25, 0.0, 0.0, 64, 64), None)).unwrap();
    let text = doc.text_blocking(2).unwrap();
    assert!(testing::make_workers(&doc) >= 1);
    std::thread::sleep(Duration::from_millis(50));
    assert!(!released.load(Ordering::SeqCst));
    drop(doc);
    // The workers go on their own threads, right after the release reaches them.
    let freed = within(Duration::from_secs(1), || released.load(Ordering::SeqCst));
    assert!(freed.is_some_and(|t| t < Duration::from_millis(500)), "bytes still held: {freed:?}");
    // A page's text is independent of the document.
    assert!(!text.string().is_empty());
}

#[test]
fn text_extraction_counts_towards_the_decoded_budget() {
    // 400 pages × 128 KB of content: 50 MB decoded if the parse kept every page it read.
    let mut content = b"BT /F1 12 Tf 72 720 Td (Decoded content budget) Tj ET\n".to_vec();
    while content.len() < 128 << 10 {
        content.extend_from_slice(b"0.5 g 72 72 1 1 re f\n");
    }
    let mut b = PdfBuilder::new();
    let catalog = b.reserve();
    let tree = b.reserve();
    let font = b.add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>");
    let stream = b.stream("", &content);
    let kids: Vec<String> = (0..400)
        .map(|_| {
            format!(
                "{} 0 R",
                b.add(format!(
                    "<< /Type /Page /Parent {tree} 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 {font} 0 R >> >> /Contents {stream} 0 R >>"
                ))
            )
        })
        .collect();
    b.set(tree, format!("<< /Type /Pages /Kids [{}] /Count 400 >>", kids.join(" ")));
    b.set(catalog, format!("<< /Type /Catalog /Pages {tree} 0 R >>"));
    let doc = open(b.finish(catalog, "")).unwrap();
    let mut most = 0;
    for page in 0..doc.page_count() {
        assert!(!doc.text_blocking(page).unwrap().string().is_empty());
        most = most.max(testing::decoded_bytes(&doc));
    }
    assert!(most <= testing::DECODED_BUDGET, "decoded content reached {} KB", most >> 10);
    assert!(most > testing::DECODED_BUDGET / 2, "the budget was never approached: {} KB", most >> 10);
}

#[test]
fn trim_drops_the_parse_and_every_workers_caches() {
    let doc = open(sample()).unwrap();
    testing::make_workers(&doc);
    for page in 0..doc.page_count() {
        render(&doc, tile(page, 2.0, 0.0, 0.0, 512, 512)).unwrap();
    }
    assert!(testing::glyph_cache_bytes(&doc).iter().any(|&b| b > 0));
    let old = testing::current_pdf(&doc);
    doc.trim();
    let gone = within(Duration::from_secs(1), || old.upgrade().is_none());
    assert!(gone.is_some(), "the old parse is still held");
    assert!(testing::glyph_cache_bytes(&doc).iter().all(|&b| b == 0));
    assert!(render(&doc, tile(0, 1.0, 0.0, 0.0, 64, 64)).is_ok());
}

#[test]
fn glyph_caches_stay_within_budget_through_the_api() {
    let alphabet: String = (b'!'..=b'~').filter(|c| !b"()\\".contains(c)).map(char::from).collect();
    let pages: Vec<_> = (0..20)
        .map(|k| {
            let size = 20.0 + k as f64 * 5.0;
            PageSpec::new("", &(0..4).map(|row| text_content(4.0, 700.0 - 150.0 * row as f64, size, &alphabet)).collect::<String>())
        })
        .collect();
    let doc = open(simple(&pages)).unwrap();
    for page in 0..doc.page_count() {
        render(&doc, tile(page, 1.0, 0.0, 0.0, 612, 792)).unwrap();
        let most = testing::glyph_cache_bytes(&doc).into_iter().max().unwrap_or(0);
        // One page's glyphs may land on top of a full cache before the next call rebuilds it.
        assert!(most <= 2 * testing::GLYPH_BUDGET, "glyphs reached {} KB", most >> 10);
    }
}

#[test]
fn worker_count_is_the_pool_size() {
    let cpus = std::thread::available_parallelism().map_or(4, |n| n.get());
    assert_eq!(worker_count() as usize, cpus.saturating_sub(1).clamp(2, 6));
}

/// Print output draws the annotations meant for print (the Print flag, NoView ones included),
/// screen output those shown on screen; appearance streams and our fallbacks alike.
#[test]
fn print_output_draws_the_annotations_meant_for_print() {
    let mut b = support::pdf::PdfBuilder::new();
    let catalog = b.reserve();
    let tree = b.reserve();
    let ap = b.stream("/Type /XObject /Subtype /Form /BBox [0 0 100 100]", b"0 0 1 rg 0 0 100 100 re f");
    let content = b.stream("", b"");
    let flags = [0, 4, 36];
    let mut annots = String::new();
    for (i, f) in flags.iter().enumerate() {
        let x = 50 + 150 * i;
        annots += &format!("<< /Subtype /Square /Rect [{x} 600 {} 700] /F {f} /AP << /N {ap} 0 R >> >> ", x + 100);
        annots += &format!("<< /Subtype /Square /Rect [{x} 300 {} 400] /F {f} /C [1 0 0] /IC [1 0 0] >> ", x + 100);
    }
    let page = b.add(format!(
        "<< /Type /Page /Parent {tree} 0 R /MediaBox [0 0 612 792] /Contents {content} 0 R /Annots [{annots}] >>"
    ));
    b.set(tree, format!("<< /Type /Pages /Kids [{page} 0 R] /Count 1 >>"));
    b.set(catalog, format!("<< /Type /Catalog /Pages {tree} 0 R >>"));
    let document = open(b.finish(catalog, "")).unwrap();
    let px = |buf: &[u8], x: usize, y: usize| {
        let i = ((792 - y) * 612 + x) * 4;
        [buf[i], buf[i + 1], buf[i + 2]]
    };
    let screen = render(&document, tile(0, 1.0, 0.0, 0.0, 612, 792)).unwrap();
    let print = render(&document, Tile { output: Output::Print, ..tile(0, 1.0, 0.0, 0.0, 612, 792) }).unwrap();
    for (i, (shown, printed)) in [(true, false), (true, true), (false, true)].into_iter().enumerate() {
        let x = 100 + 150 * i;
        let f = flags[i];
        assert_eq!(px(&screen, x, 650) == [0, 0, 255], shown, "/F {f} appearance on screen");
        assert_eq!(px(&print, x, 650) == [0, 0, 255], printed, "/F {f} appearance in print");
        assert_eq!(px(&screen, x, 350) == [255, 0, 0], shown, "/F {f} fallback on screen");
        assert_eq!(px(&print, x, 350) == [255, 0, 0], printed, "/F {f} fallback in print");
    }
}

/// Records what the core logs.
struct Recorder(std::sync::Mutex<Vec<(u8, String)>>);

impl LogSink for Recorder {
    fn log(&self, level: u8, message: String) {
        self.0.lock().unwrap().push((level, message));
    }
}

#[test]
fn panics_are_logged_as_errors() {
    let recorder = Arc::new(Recorder(Default::default()));
    set_log_sink(recorder.clone());
    let _ = testing::guarded(|| -> Result<(), CoreError> { panic!("boom logged in an export") });
    let _ = pool().run_blocking(Lane::Visible, |_| -> Result<(), CoreError> { panic!("boom logged on the pool") });
    let logged = recorder.0.lock().unwrap().clone();
    for message in ["boom logged in an export", "boom logged on the pool"] {
        assert!(logged.iter().any(|(level, s)| *level == 2 && s.contains(message)), "{message}: {logged:?}");
    }
    // The document is still usable.
    let doc = open(sample()).unwrap();
    assert!(render(&doc, tile(0, 0.2, 0.0, 0.0, 32, 32)).is_ok());
    assert!(!doc.text_blocking(1).unwrap().string().is_empty());
}

fn documents() -> Vec<Vec<u8>> {
    let mut all = vec![sample()];
    all.extend(std::fs::read(support::assets().join("large.pdf")));
    all
}

/// The action the API makes of an internal one.
fn converted(raw: &testing::RawAction, strings: &[u8]) -> Action {
    let dest = raw.dest;
    let has = |flag: u32| dest.flags as u32 & flag != 0;
    match raw.kind {
        testing::ACTION_GOTO => Action::GoTo {
            destination: Destination {
                page: dest.page as u32,
                left: has(testing::DEST_HAS_LEFT).then_some(dest.left as f64),
                top: has(testing::DEST_HAS_TOP).then_some(dest.top as f64),
            },
        },
        testing::ACTION_URI => Action::Uri { uri: support::string(strings, raw.str_off, raw.str_len) },
        testing::ACTION_NAMED => Action::Named {
            action: match raw.named {
                testing::NAMED_NEXT => NamedAction::Next,
                testing::NAMED_PREV => NamedAction::Previous,
                testing::NAMED_FIRST => NamedAction::First,
                _ => NamedAction::Last,
            },
        },
        _ => Action::Unsupported,
    }
}

#[test]
fn pages_links_and_outline_are_the_internal_results() {
    for bytes in documents() {
        let doc = open(bytes).unwrap();
        let infos = testing::page_infos(&doc);
        assert_eq!(doc.page_count() as usize, infos.len());
        for (b, info) in doc.pages().iter().zip(&infos) {
            assert_eq!([b.crop.x0, b.crop.y0, b.crop.x1, b.crop.y1], [info.crop_x0, info.crop_y0, info.crop_x1, info.crop_y1]);
            assert_eq!(b.rotation as i32, info.rotation);
        }
        for page in 0..doc.page_count() {
            let (raw, quads, strings) = testing::links(&doc, page);
            let links = doc.links(page).unwrap();
            assert_eq!(links.len(), raw.len());
            for (l, r) in links.iter().zip(&raw) {
                assert_eq!([l.rect.x0, l.rect.y0, l.rect.x1, l.rect.y1], [r.rect.x0, r.rect.y0, r.rect.x1, r.rect.y1].map(f64::from));
                let first = r.quad_first as usize;
                let want: Vec<_> = quads[first..first + r.quad_count as usize]
                    .iter()
                    .map(|q| [q.x0, q.y0, q.x1, q.y1, q.x2, q.y2, q.x3, q.y3].map(f64::from))
                    .collect();
                let got: Vec<_> = l.quads.iter().map(|q| [q.x0, q.y0, q.x1, q.y1, q.x2, q.y2, q.x3, q.y3]).collect();
                assert_eq!(got, want);
                assert_eq!(l.action, converted(&r.action, &strings));
            }
        }
        fn flatten(items: &[OutlineItem], depth: u32, out: &mut Vec<(u32, Option<String>, Action)>) {
            for item in items {
                out.push((depth, item.title.clone(), item.action.clone()));
                flatten(&item.children, depth + 1, out);
            }
        }
        let mut flat = Vec::new();
        flatten(&doc.outline().unwrap(), 0, &mut flat);
        let (raw, strings) = testing::outline(&doc);
        assert_eq!(flat.len(), raw.len());
        for ((depth, title, action), item) in flat.iter().zip(&raw) {
            assert_eq!(*depth, item.depth);
            let raw_title = support::string(&strings, item.title_off, item.title_len);
            assert_eq!(title.as_deref(), (item.has_title != 0).then_some(raw_title.as_str()));
            assert_eq!(*action, converted(&item.action, &strings));
        }
    }
}

#[test]
fn text_from_the_pool_is_the_text_of_a_worker() {
    for bytes in documents() {
        let doc = open(bytes).unwrap();
        let mut worker = testing::Worker::new(&doc);
        for page in (0..doc.page_count()).step_by(37) {
            let (text, local) = (doc.text_blocking(page).unwrap(), worker.text(page).unwrap().unwrap());
            assert_eq!(text.string(), local.string(), "page {page}");
            assert_eq!(testing::items(&text), testing::items(&local), "page {page}");
            assert_eq!(testing::lines(&text), testing::lines(&local), "page {page}");
        }
    }
}

#[test]
fn tiles_are_drawn_with_the_flags_their_output_asks_for() {
    let embolden = if cfg!(target_os = "macos") { testing::RENDER_EMBOLDEN } else { 0 };
    for bytes in documents() {
        let doc = open(bytes).unwrap();
        let mut worker = testing::Worker::new(&doc);
        for page in (0..doc.page_count()).step_by(97) {
            for (night, output, flags) in [
                (false, Output::Screen, embolden),
                (true, Output::Screen, embolden | testing::RENDER_NIGHT),
                (false, Output::Print, testing::RENDER_PRINT),
                (true, Output::Print, testing::RENDER_PRINT | testing::RENDER_NIGHT),
            ] {
                let t = Tile { night, output, ..tile(page, 1.5, 33.25, 47.5, 300, 200) };
                let request = support::tile(page, flags, 1.5, 33.25, 47.5, 300, 200);
                let mut want = vec![0; 300 * 200 * 4];
                assert_eq!(worker.render(&request, &mut want), Ok(testing::OK));
                assert!(render(&doc, t).unwrap() == want, "page {page} {t:?}");
            }
        }
    }
}
