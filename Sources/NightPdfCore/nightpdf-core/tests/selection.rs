mod api_support;
mod support;

use std::sync::{Arc, LazyLock};

use api_support::{block_on, open};
use nightpdf_core::api::{CancelToken, Document, PagePoint, Point, TextPosition, TextRange, TextSpan, TextUnit};
use nightpdf_core::testing;
use proptest::prelude::*;
use support::pdf::{PageSpec, simple, text_content};

const TEXT_PAGES: usize = testing::TEXT_PAGES.get();
const LINK_PAGES: usize = testing::LINK_PAGES.get();

fn pages(pages: &[&[&str]]) -> Arc<Document> {
    let line = |(i, text): (usize, &&str)| text_content(72.0, 700.0 - 30.0 * i as f64, 24.0, text);
    let page = |lines: &&[&str]| PageSpec::new("", &lines.iter().enumerate().map(line).collect::<Vec<_>>().join("\n"));
    open(simple(&pages.iter().map(page).collect::<Vec<_>>())).unwrap()
}

fn at(page: usize, offset: usize) -> TextPosition {
    TextPosition { page, offset }
}

fn span((a, b): (usize, usize), (c, d): (usize, usize)) -> TextSpan {
    TextSpan { start: at(a, b), end: at(c, d) }
}

#[test]
fn texts_and_links_are_kept_for_the_pages_used_last() {
    let doc = pages(&vec![&["x"][..]; LINK_PAGES + 2]);
    for page in (0..doc.page_count()).chain([2, 0]) {
        doc.links(page);
    }
    let links = testing::kept_pages(&doc).1;
    assert_eq!((links.len(), links[0], &links[links.len() - 2..]), (LINK_PAGES, 4, &[2, 0][..]));
    for page in 0..=TEXT_PAGES {
        doc.text_blocking(page).unwrap();
    }
    assert!(doc.text_if_loaded(0).is_none(), "the least recently used page goes first");
    assert!(Arc::ptr_eq(&doc.text_if_loaded(1).unwrap(), &block_on(doc.clone().text(1, CancelToken::new())).unwrap()));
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
    fn positions_move_and_measure_across_pages(page in 0usize..5, offset in 0usize..30, by in -80isize..80) {
        let doc = &*WALK;
        let from = at(page, offset.min(doc.end_of_page(page).offset));
        match doc.move_position(from, by) {
            Some(to) => {
                prop_assert_eq!((doc.offset_between(from, to), doc.move_position(to, -by)), (by, Some(from)));
                prop_assert_eq!(by.cmp(&0), to.cmp(&from));
                let text = doc.span_text(TextSpan { start: to, end: from }, false);
                prop_assert_eq!(text.encode_utf16().count() as isize, by.abs());
            }
            None => {
                prop_assert!(by > doc.offset_between(from, doc.end_of_page(4)) || by < doc.offset_between(from, at(0, 0)))
            }
        }
    }
}

fn spot(x: f64, y: f64) -> PagePoint {
    PagePoint { page: 0, point: Point::new(x, y) }
}

#[test]
fn units_at_points_and_the_text_quads_and_carets_of_spans() {
    let doc = pages(&[&["Hello world", "Second line"], &["Next page"]]);
    assert_eq!(doc.span_at(spot(100.0, 705.0), TextUnit::Word, true, false), None, "not loaded, not loading");
    assert_eq!(doc.end_of_page(1), at(1, u32::MAX as usize));
    let text = doc.text_blocking(0).unwrap();
    let quads = |start, end| text.quads(TextRange { start, end });
    let d = quads(10, 11)[0];
    let unit = |unit| doc.span_at(spot(d.p1.x - 1.0, d.bounds().center().y), unit, true, false);
    assert_eq!(unit(TextUnit::Word), Some(span((0, 6), (0, 11))), "the right half of its last letter");
    assert_eq!(unit(TextUnit::Line), Some(span((0, 0), (0, 11))));
    assert_eq!(unit(TextUnit::Character), Some(span((0, 11), (0, 11))));
    assert!(doc.span_at(spot(20.0, 20.0), TextUnit::Word, false, false).is_none());
    assert!(doc.span_at(spot(20.0, 20.0), TextUnit::Word, true, false).is_some());

    let (end0, across) = (doc.end_of_page(0), span((1, 4), (0, 6)));
    assert_eq!((doc.span_text(across, false), doc.span_is_loaded(across)), ("world\nSecond line\n".into(), false));
    assert_eq!(block_on(doc.clone().span_text_loading(across, CancelToken::new())).unwrap(), "world\nSecond line\nNext");
    assert!(doc.span_is_loaded(across));
    assert_eq!(doc.range_on_page(across, 0), Some(TextRange { start: 6, end: end0.offset }));
    let lines = |pages: Vec<usize>| pages.iter().map(|page| doc.span_quads(across, pages.clone()).get(page).map(Vec::len)).collect::<Vec<_>>();
    assert_eq!(lines(vec![0, 1, 5]), [Some(2), Some(1), None]);
    assert_eq!(doc.span_quads(across, vec![1]).len(), 1);
    assert!(doc.span_quads(span((0, 3), (0, 3)), vec![0, 1]).is_empty());

    let (w, last) = (quads(6, 7)[0], quads(end0.offset - 1, end0.offset)[0]);
    let caret = |at| doc.caret(at).map(|c| c.corners());
    assert_eq!(caret(at(0, 6)), Some([w.p0, w.p0, w.p3, w.p3]), "the leading edge");
    assert_eq!(caret(end0), Some([last.p1, last.p1, last.p2, last.p2]), "the trailing edge at the end");
}
