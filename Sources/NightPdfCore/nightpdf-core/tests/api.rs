//! The UniFFI API (src/api.rs), called the way the generated Swift calls it.

mod api_support;
mod support;

use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::Duration;

use api_support::*;
use nightpdf_core::api::*;
use nightpdf_core::testing;
use support::pdf::{PageSpec, PdfBuilder, simple, text_content};

#[test]
fn open_reports_each_failure() {
    assert_eq!(open(b"not a pdf at all".to_vec()).err(), Some(CoreError::Invalid));
    assert_eq!(open(Vec::new()).err(), Some(CoreError::Invalid));
    let mut b = PdfBuilder::new();
    let catalog = b.reserve();
    let tree = b.add("<< /Type /Pages /Kids [] /Count 0 >>");
    b.set(catalog, format!("<< /Type /Catalog /Pages {tree} 0 R >>"));
    assert_eq!(open(b.finish(catalog, "")).err(), Some(CoreError::NoPages));
}

#[test]
fn every_failed_open_releases_the_bytes() {
    for bytes in [b"not a pdf at all".to_vec(), Vec::new()] {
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
        doc.pages().iter().map(|b| (b.crop, b.rotation)).collect::<Vec<_>>(),
        [
            (Rect::new(10.125, 20.5, 290.0625, 380.25), 90),
            (Rect::new(0.0, 0.0, 612.0, 792.0), 270),
            (Rect::new(0.0, 0.0, 200.0, 100.0), 180),
        ]
    );
}

#[test]
fn text_async_and_blocking_agree() {
    let doc = open(fetched("tracemonkey")).unwrap();
    for page in 0..doc.page_count() {
        let blocking = doc.text_blocking(page).unwrap();
        doc.trim();
        let awaited = block_on(doc.clone().text(page, CancelToken::new())).unwrap();
        assert_eq!(blocking.string(), awaited.string());
        let text = blocking.string();
        assert_eq!(quads(&blocking, 0, units(&text)), quads(&awaited, 0, usize::MAX));
    }
    assert!(doc.text_blocking(0).unwrap().string().starts_with("Trace-based Just-in-Time Type Specialization"));
    assert_eq!(doc.text_blocking(doc.page_count()).err(), Some(CoreError::PageRange));
    assert_eq!(block_on(doc.clone().text(usize::MAX, CancelToken::new())).err(), Some(CoreError::PageRange));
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

fn units(s: &str) -> usize {
    s.encode_utf16().count()
}

fn quads(text: &PageText, start: usize, end: usize) -> Vec<Quad> {
    text.quads(TextRange { start, end })
}

fn bounds(text: &PageText, start: usize, end: usize) -> Rect {
    quads(text, start, end)[0].bounds()
}

#[test]
fn text_queries_answer_in_utf16_offsets() {
    let text = two_lines();
    let string = text.string();
    assert!(string.starts_with("Hello world\nSecond line"), "{string:?}");
    assert_eq!(text.word(7), TextRange { start: 6, end: 11 });
    assert_eq!(text.word(5), TextRange { start: 5, end: 6 });
    assert_eq!(text.line(14), TextRange { start: 12, end: 23 });
    let lines = quads(&text, 0, 23);
    assert_eq!(lines.len(), 2);
    assert!(lines[0].bounds().y0 > lines[1].bounds().y1, "{lines:?}");
    let hit = text.hit(bounds(&text, 6, 11).center(), false).unwrap();
    assert!((6..=11).contains(&hit), "{hit}");
    assert_eq!(text.hit(Point::new(10.0, 10.0), false), None);
    assert_eq!(text.hit(Point::new(10.0, 10.0), true), Some(12), "nearest is the start of the lower line");
    assert!(units(&string) >= 23);
}

#[test]
fn text_queries_clamp_hostile_input() {
    let text = two_lines();
    let len = units(&text.string());
    assert_eq!(text.word(usize::MAX), text.word(len));
    let last = text.word(len + 100);
    assert!(last.start < last.end && last.end == len, "the last word: {last:?}");
    assert_eq!(text.line(usize::MAX), text.line(len));
    assert!(quads(&text, usize::MAX, 0).is_empty());
    assert!(quads(&text, 9, 3).is_empty());
    assert_eq!(quads(&text, 0, usize::MAX), quads(&text, 0, len));
    assert_eq!(text.hit(Point::new(f64::NAN, 0.0), true), None);
    assert_eq!(text.hit(Point::new(0.0, f64::INFINITY), true), None);
    // Far but finite points still find the nearest character.
    assert!(text.hit(Point::new(1e300, -1e300), true).is_some());
    assert!(text.hit(Point::new(-1e300, 1e300), true).is_some());
    assert_eq!(text.hit(Point::new(1e300, 1e300), false), None);
    let empty = open(simple(&[PageSpec::new("", "")])).unwrap().text_blocking(0).unwrap();
    assert_eq!(empty.string(), "");
    assert_eq!(empty.hit(Point::new(1.0, 1.0), true), None);
    assert_eq!(empty.word(5), TextRange { start: 0, end: 0 });
    assert_eq!(empty.line(5), TextRange { start: 0, end: 0 });
    assert!(quads(&empty, 0, 5).is_empty());
    assert_eq!(empty.range_under(Rect::new(0.0, 0.0, 1e9, 1e9), vec![]), None);
}

#[test]
fn range_under_counts_visible_characters_centred_on_the_link() {
    let text = two_lines();
    let around = bounds(&text, 6, 11).inflate(1.0, 1.0);
    assert_eq!(text.range_under(around, vec![]), Some(TextRange { start: 6, end: 11 }));
    // Corners in any order.
    let flipped = Rect::new(around.x1, around.y1, around.x0, around.y0);
    assert_eq!(text.range_under(flipped, vec![]), Some(TextRange { start: 6, end: 11 }));

    // The quads narrow the rectangle: only the first two letters of "world".
    let wo = quads(&text, 6, 8)[0];
    assert_eq!(text.range_under(around, vec![wo]), Some(TextRange { start: 6, end: 8 }));
    let corners = [(0.0, 0.0), (1.0, 0.0), (1.0, 1.0), (0.0, 1.0)].map(Point::from);
    let elsewhere = Quad { p0: corners[0], p1: corners[1], p2: corners[2], p3: corners[3] };
    assert_eq!(text.range_under(around, vec![elsewhere]), None);

    // Bottom and left edges count, top and right don't: a rectangle ending at the centre of
    // the "d" leaves it out; one starting there takes it in.
    let d_centre = bounds(&text, 10, 11).center().x;
    let to_d = Rect { x1: d_centre, ..around };
    assert_eq!(text.range_under(to_d, vec![]), Some(TextRange { start: 6, end: 10 }));
    let from_d = Rect { x0: d_centre, ..around };
    assert_eq!(text.range_under(from_d, vec![]), Some(TextRange { start: 10, end: 11 }));

    // The line break after "world" sits on the d's right edge: never counted.
    let past_d = Rect { x0: d_centre + 0.01, ..around };
    assert_eq!(text.range_under(past_d, vec![]), None);

    // Invisible text never counts.
    let hidden = text.string().find("hidden").map(|i| units(&text.string()[..i])).unwrap();
    let over_hidden = bounds(&text, hidden, hidden + 6).inflate(1.0, 1.0);
    assert_eq!(text.range_under(over_hidden, vec![]), None);
}

#[test]
fn bad_tiles_fail_and_leave_the_bitmap_alone() {
    let doc = open(fetched("tracemonkey")).unwrap();
    let mut pixels = vec![7u8; 64];
    let mut draw = |tile, bytes_per_row| doc.render_tile(tile, pixels.as_mut_ptr() as u64, bytes_per_row);
    for bad in [
        tile(0, 1.0, 0.0, 0.0, 0, 2),
        tile(0, 1.0, 0.0, 0.0, 8193, 1),
        tile(0, 0.0, 0.0, 0.0, 2, 2),
        tile(0, f64::NAN, 0.0, 0.0, 2, 2),
        tile(0, 256.5, 0.0, 0.0, 2, 2),
        tile(0, 1.0, f64::INFINITY, 0.0, 2, 2),
    ] {
        assert!(matches!(draw(bad, bad.width * 4), Err(CoreError::Failed { .. })), "{bad:?}");
    }
    assert!(matches!(draw(tile(0, 1.0, 0.0, 0.0, 2, 2), 7), Err(CoreError::Failed { .. })), "rows shorter than the tile");
    assert_eq!(draw(tile(14, 1.0, 0.0, 0.0, 4, 4), 16), Err(CoreError::PageRange));
    assert!(pixels.iter().all(|&v| v == 7));
    // The top scale the viewer asks for still renders.
    assert!(render(&doc, tile(0, 256.0, 100.0 * 256.0, 100.0 * 256.0, 16, 16)).is_ok());
}

/// Rows go where the caller's bitmap has them, blue first; the rest of it is left alone.
#[test]
fn tiles_are_drawn_into_part_of_a_bitmap() {
    let doc = open(simple(&[PageSpec::new("/MediaBox [0 0 4 2]", "1 0 0 rg 0 0 4 1 re f")])).unwrap();
    let mut bitmap = vec![7u8; 24 * 2];
    doc.render_tile(tile(0, 1.0, 0.0, 0.0, 4, 2), bitmap.as_mut_ptr() as u64, 24).unwrap();
    let row = |pixel: [u8; 4]| [pixel.repeat(4), vec![7; 8]].concat();
    assert_eq!(bitmap, [row([255; 4]), row([0, 0, 255, 255])].concat());
}

#[test]
fn tiles_are_opaque_and_drawn_on_paper() {
    let doc = open(fetched("tracemonkey")).unwrap();
    for t in [tile(0, 0.5, 0.0, 0.0, 306, 396), Tile { night: true, ..tile(1, 2.0, 100.5, 200.25, 256, 128) }] {
        let drawn = render(&doc, t).unwrap();
        assert!(drawn.chunks_exact(4).all(|p| p[3] == 255), "opaque");
        let paper = if t.night { 25 } else { 255 };
        assert_eq!(&drawn[..4], &[paper, paper, paper, 255], "the corner is paper");
        assert!(drawn.chunks_exact(4).any(|p| p[0] != paper), "something is drawn");
    }
}

#[test]
fn throwing_exports_turn_panics_into_failed() {
    let result: Result<u32, CoreError> = testing::guarded(|| panic!("boom in an export"));
    assert_eq!(result, Err(CoreError::Failed { message: "boom in an export".into() }));
    assert_eq!(testing::guarded(|| Ok(5)), Ok(5));
    let answer: Vec<Quad> = testing::query(Vec::new(), || panic!("boom in a query"));
    assert!(answer.is_empty());
    // A panic on a pool thread fails that call only; the thread goes on.
    let doc = open(fetched("tracemonkey")).unwrap();
    assert_eq!(testing::panic_on_the_pool(&doc), Err(CoreError::Failed { message: "boom on the pool".into() }));
    assert!(render(&doc, tile(0, 1.0, 0.0, 0.0, 64, 64)).is_ok());
}

#[test]
fn the_bytes_live_as_long_as_the_document_and_its_workers() {
    let (doc, released) = open_tracked(fetched("tracemonkey"));
    let doc = doc.unwrap();
    render(&doc, tile(0, 1.0, 0.0, 0.0, 64, 64)).unwrap();
    block_on(doc.clone().text(1, CancelToken::new())).unwrap();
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
    let doc = open(fetched("tracemonkey")).unwrap();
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
    let _ = testing::panic_on_the_pool(&open(fetched("tracemonkey")).unwrap());
    let logged = recorder.0.lock().unwrap().clone();
    for message in ["boom logged in an export", "boom on the pool"] {
        assert!(logged.iter().any(|(level, s)| *level == 2 && s.contains(message)), "{message}: {logged:?}");
    }
    // The document is still usable.
    let doc = open(fetched("tracemonkey")).unwrap();
    assert!(render(&doc, tile(0, 0.2, 0.0, 0.0, 32, 32)).is_ok());
    assert!(!doc.text_blocking(1).unwrap().string().is_empty());
}

#[test]
fn tiles_are_drawn_with_the_flags_they_ask_for() {
    let embolden = if cfg!(target_os = "macos") { testing::RENDER_EMBOLDEN } else { 0 };
    for (name, bytes) in support::documents() {
        let doc = open(bytes).unwrap();
        let mut worker = testing::Worker::new(&doc);
        for page in 0..doc.page_count() {
            for (night, flags) in [(false, embolden), (true, embolden | testing::RENDER_NIGHT)] {
                let t = Tile { night, ..tile(page, 1.5, 33.25, 47.5, 300, 200) };
                let request = support::tile(page, flags, 1.5, 33.25, 47.5, 300, 200);
                let mut want = vec![0; 300 * 200 * 4];
                assert_eq!(worker.render(&request, &mut want), Ok(()));
                want.chunks_exact_mut(4).for_each(|pixel| pixel.swap(0, 2));
                assert!(render(&doc, t).unwrap() == want, "{name} page {page} {t:?}");
            }
        }
    }
}
