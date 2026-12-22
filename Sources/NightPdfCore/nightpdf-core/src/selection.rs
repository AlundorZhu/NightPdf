use std::collections::HashMap;
use std::sync::Arc;

use crate::api::{
    CoreError, Document, PagePoint, PageText, Point, Quad, TextPosition, TextRange, TextSpan, TextUnit, query,
};

pub const END: usize = u32::MAX as usize;

fn ordered(span: TextSpan) -> (TextPosition, TextPosition) {
    if span.end < span.start { (span.end, span.start) } else { (span.start, span.end) }
}

fn loaded(doc: &Document, page: usize, load: bool) -> Option<Arc<PageText>> {
    if load { doc.text_blocking(page).ok() } else { doc.kept_text(page) }
}

fn len(doc: &Document, page: usize) -> usize {
    doc.kept_text(page).map_or(0, |text| text.inner.utf16.len())
}

fn last_page(doc: &Document, end: TextPosition) -> usize {
    end.page.min(doc.page_count().saturating_sub(1))
}

fn part(start: TextPosition, end: TextPosition, page: usize, len: usize) -> Option<TextRange> {
    if page < start.page || page > end.page {
        return None;
    }
    let start = if page == start.page { start.offset.min(len) } else { 0 };
    let end = if page == end.page { end.offset.min(len) } else { len };
    (end > start).then_some(TextRange { start, end })
}

fn part_text(text: &PageText, start: TextPosition, end: TextPosition, page: usize) -> String {
    part(start, end, page, text.inner.utf16.len())
        .map_or_else(String::new, |range| String::from_utf16_lossy(&text.inner.utf16[range.start..range.end]))
}

pub fn span_at(doc: &Document, spot: PagePoint, unit: TextUnit, nearest: bool, load: bool) -> Option<TextSpan> {
    let PagePoint { page, point } = spot;
    let text = loaded(doc, page, load)?;
    let offset = text.hit(point, nearest)?;
    let range = match unit {
        TextUnit::Character => TextRange { start: offset, end: offset },
        TextUnit::Word => around(&text, offset, point, PageText::word),
        TextUnit::Line => around(&text, offset, point, PageText::line),
    };
    Some(TextSpan { start: TextPosition { page, offset: range.start }, end: TextPosition { page, offset: range.end } })
}

/// The unit (word or line) holding the character under the point: the caret offset is after
/// that character when the point is in its right half, which would give the next unit.
fn around(text: &PageText, offset: usize, point: Point, unit: fn(&PageText, usize) -> TextRange) -> TextRange {
    let after = unit(text, offset);
    if offset == 0 {
        return after;
    }
    let before = unit(text, offset - 1);
    let is_before = text.quads(before).iter().any(|quad| quad.contains(point)) || after.end == after.start;
    if is_before { before } else { after }
}

pub fn text(doc: &Document, span: TextSpan, load: bool) -> String {
    let (start, end) = ordered(span);
    let last = last_page(doc, end);
    if start.page > last {
        return String::new();
    }
    let parts: Vec<String> = (start.page..=last)
        .map(|page| loaded(doc, page, load).map_or_else(String::new, |text| part_text(&text, start, end, page)))
        .collect();
    parts.join("\n")
}

pub fn is_loaded(doc: &Document, span: TextSpan) -> bool {
    let (start, end) = ordered(span);
    (start.page..=last_page(doc, end)).all(|page| doc.kept_text(page).is_some())
}

pub async fn text_loading(doc: &Arc<Document>, span: TextSpan) -> Result<String, CoreError> {
    let (start, end) = ordered(span);
    let last = last_page(doc, end);
    let mut parts = Vec::new();
    if start.page <= last {
        for page in start.page..=last {
            let text = doc.load_text(page).await?;
            parts.push(query(String::new(), || part_text(&text, start, end, page)));
        }
    }
    Ok(parts.join("\n"))
}

pub fn quads(doc: &Document, span: TextSpan, pages: &[usize]) -> HashMap<usize, Vec<Quad>> {
    let on_page = |&page: &usize| {
        let quads = doc.kept_text(page)?.quads(range_on_page(doc, span, page)?);
        (!quads.is_empty()).then_some((page, quads))
    };
    pages.iter().filter_map(on_page).collect()
}

pub fn range_on_page(doc: &Document, span: TextSpan, page: usize) -> Option<TextRange> {
    let (start, end) = ordered(span);
    part(start, end, page, doc.kept_text(page)?.inner.utf16.len())
}

/// Between two pages lies one line break; a page whose text isn't loaded counts as empty.
pub fn moved(doc: &Document, position: TextPosition, by: isize) -> Option<TextPosition> {
    let count = doc.page_count();
    if position.page >= count {
        return None;
    }
    let mut page = position.page;
    let mut offset = (position.offset.min(len(doc, page)) as isize).checked_add(by)?;
    while offset > len(doc, page) as isize {
        offset -= len(doc, page) as isize + 1;
        page += 1;
        if page >= count {
            return None;
        }
    }
    while offset < 0 {
        page = page.checked_sub(1)?;
        offset += len(doc, page) as isize + 1;
    }
    Some(TextPosition { page, offset: offset as usize })
}

pub fn offset_between(doc: &Document, from: TextPosition, to: TextPosition) -> isize {
    let (lower, upper) = if to < from { (to, from) } else { (from, to) };
    let at = |p: TextPosition| p.offset.min(len(doc, p.page)) as isize;
    let count = if lower.page == upper.page {
        at(upper) - at(lower)
    } else {
        let middle: isize =
            (lower.page + 1..upper.page.min(doc.page_count())).map(|page| len(doc, page) as isize).sum();
        len(doc, lower.page) as isize - at(lower) + middle + (upper.page - lower.page) as isize + at(upper)
    };
    if to < from { -count } else { count }
}

pub fn end_of_page(doc: &Document, page: usize) -> TextPosition {
    TextPosition { page, offset: doc.kept_text(page).map_or(END, |text| text.inner.utf16.len()) }
}

/// A line at the edge of the character after the position, or the trailing edge of the one
/// before it at the end of a line.
pub fn caret(doc: &Document, position: TextPosition) -> Option<Quad> {
    let text = doc.kept_text(position.page)?;
    let (offset, len) = (position.offset, text.inner.utf16.len());
    let quads = |start: usize, end: usize| text.quads(TextRange { start, end });
    let leading = if offset < len { quads(offset, offset + 1).first().copied() } else { None };
    if let Some(quad) = leading {
        return Some(Quad { p1: quad.p0, p2: quad.p3, ..quad });
    }
    let at = offset.min(len);
    let trailing = if at > 0 { quads(at - 1, at).last().copied() } else { None };
    trailing.map(|quad| Quad { p0: quad.p1, p3: quad.p2, ..quad })
}
