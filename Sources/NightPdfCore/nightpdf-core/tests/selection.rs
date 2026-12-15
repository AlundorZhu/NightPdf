mod api_support;
mod support;

use std::sync::{Arc, LazyLock};

use api_support::{block_on, open};
use nightpdf_core::api::{Document, Lane, TextPosition, TextRange, TextSpan, TextUnit};
use nightpdf_core::testing;
use proptest::prelude::*;
use support::pdf::{PageSpec, simple, text_content};

fn pages(pages: &[&[&str]]) -> Arc<Document> {
    let line = |(i, text): (usize, &&str)| text_content(72.0, 700.0 - 30.0 * i as f64, 24.0, text);
    let page = |lines: &&[&str]| PageSpec::new("", &lines.iter().enumerate().map(line).collect::<Vec<_>>().join("\n"));
    open(simple(&pages.iter().map(page).collect::<Vec<_>>())).unwrap()
}

fn at(page: u32, offset: u32) -> TextPosition {
    TextPosition { page, offset }
}

fn span((a, b): (u32, u32), (c, d): (u32, u32)) -> TextSpan {
    TextSpan { start: at(a, b), end: at(c, d) }
}

#[test]
fn texts_and_links_are_kept_for_the_pages_used_last() {
    let doc = pages(&vec![&["x"][..]; testing::LINK_PAGES + 2]);
    for page in (0..doc.page_count()).chain([2, 0]) {
        doc.links(page).unwrap();
    }
    let links = testing::kept_pages(&doc).1;
    assert_eq!((links.len(), links[0], &links[links.len() - 2..]), (testing::LINK_PAGES, 4, &[2, 0][..]));
    for page in 0..=testing::TEXT_PAGES as u32 {
        doc.text_blocking(page).unwrap();
    }
    assert!(doc.text_if_loaded(0).is_none(), "the least recently used page goes first");
    assert!(Arc::ptr_eq(&doc.text_if_loaded(1).unwrap(), &block_on(doc.text(1, Lane::Interactive, None)).unwrap()));
    block_on(doc.text(30, Lane::Search, None)).unwrap();
    assert!(doc.text_if_loaded(30).is_none(), "search doesn't fill it");
    doc.trim();
    assert_eq!(testing::kept_pages(&doc), (vec![], vec![]));
}

static WALK: LazyLock<Arc<Document>> = LazyLock::new(|| {
    let doc = pages(&[&["Hello world", "Second line"], &[], &["One"], &["a b c", "d"], &["end"]]);
    (0..5).for_each(|page| drop(doc.text_blocking(page).unwrap()));
    doc
});

proptest! {
    #[test]
    fn positions_move_and_measure_across_pages(page in 0u32..5, offset in 0u32..30, by in -80i64..80) {
        let doc = &*WALK;
        let from = at(page, offset.min(doc.end_of_page(page).offset));
        match doc.move_position(from, by) {
            Some(to) => {
                prop_assert_eq!((doc.offset_between(from, to), doc.move_position(to, -by)), (by, Some(from)));
                prop_assert_eq!(by.cmp(&0), to.cmp(&from));
                let text = doc.span_text(TextSpan { start: to, end: from }, false);
                prop_assert_eq!(text.encode_utf16().count() as i64, by.abs());
            }
            None => {
                prop_assert!(by > doc.offset_between(from, doc.end_of_page(4)) || by < doc.offset_between(from, at(0, 0)))
            }
        }
    }
}

#[test]
fn units_at_points_and_the_text_quads_and_carets_of_spans() {
    let doc = pages(&[&["Hello world", "Second line"], &["Next page"]]);
    assert_eq!(doc.span_at(0, 100.0, 705.0, TextUnit::Word, true, false), None, "not loaded, not loading");
    assert_eq!(doc.end_of_page(1), at(1, u32::MAX));
    let text = doc.text_blocking(0).unwrap();
    let d = text.quads(10, 11)[0];
    let unit = |unit| doc.span_at(0, d.x1 - 1.0, (d.y0 + d.y2) / 2.0, unit, true, false);
    assert_eq!(unit(TextUnit::Word), Some(span((0, 6), (0, 11))), "the right half of its last letter");
    assert_eq!(unit(TextUnit::Line), Some(span((0, 0), (0, 11))));
    assert_eq!(unit(TextUnit::Character), Some(span((0, 11), (0, 11))));
    assert!(doc.span_at(0, 20.0, 20.0, TextUnit::Word, false, false).is_none());
    assert!(doc.span_at(0, 20.0, 20.0, TextUnit::Word, true, false).is_some());

    let (end0, across) = (doc.end_of_page(0), span((1, 4), (0, 6)));
    assert_eq!((doc.span_text(across, false), doc.span_is_loaded(across)), ("world\nSecond line\n".into(), false));
    assert_eq!(block_on(doc.span_text_loading(across, None)).unwrap(), "world\nSecond line\nNext");
    assert!(doc.span_is_loaded(across));
    assert_eq!(doc.range_on_page(across, 0), Some(TextRange { start: 6, end: end0.offset }));
    let quads: Vec<_> = doc.span_quads(across, 0, 5).iter().map(|p| (p.page, p.quads.len())).collect();
    assert_eq!((quads, doc.span_quads(across, 1, 1)[0].page), (vec![(0, 2), (1, 1)], 1));
    assert!(doc.span_quads(span((0, 3), (0, 3)), 0, 1).is_empty());

    let (w, last) = (text.quads(6, 7)[0], text.quads(end0.offset - 1, end0.offset)[0]);
    let caret = doc.caret(at(0, 6)).unwrap();
    assert_eq!((caret.x0, caret.x1, caret.x2, caret.x3), (w.x0, w.x0, w.x3, w.x3), "the leading edge");
    assert_eq!(doc.caret(end0).map(|c| (c.x0, c.x3)), Some((last.x1, last.x2)), "the trailing edge at the end");
}
