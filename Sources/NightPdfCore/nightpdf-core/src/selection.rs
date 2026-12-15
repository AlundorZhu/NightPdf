use std::sync::Arc;

use crate::api::{
    CancelToken, CoreError, Document, Lane, PageQuads, PageText, Quad, TextPosition, TextRange, TextSpan, TextUnit,
    quad_contains, query,
};

pub const END: u32 = u32::MAX;

fn ordered(span: TextSpan) -> (TextPosition, TextPosition) {
    if span.end < span.start { (span.end, span.start) } else { (span.start, span.end) }
}

fn loaded(doc: &Document, page: u32, load: bool) -> Option<Arc<PageText>> {
    if load { doc.text_blocking(page).ok() } else { doc.texts.get(page) }
}

fn len(doc: &Document, page: u32) -> u32 {
    doc.texts.get(page).map_or(0, |text| text.inner.utf16_len())
}

fn last_page(doc: &Document, end: TextPosition) -> u32 {
    end.page.min(doc.page_count().saturating_sub(1))
}

fn part(start: TextPosition, end: TextPosition, page: u32, len: u32) -> Option<(u32, u32)> {
    if page < start.page || page > end.page {
        return None;
    }
    let lower = if page == start.page { start.offset.min(len) } else { 0 };
    let upper = if page == end.page { end.offset.min(len) } else { len };
    (upper > lower).then_some((lower, upper))
}

fn part_text(text: &PageText, start: TextPosition, end: TextPosition, page: u32) -> String {
    part(start, end, page, text.inner.utf16_len())
        .map_or_else(String::new, |(a, b)| String::from_utf16_lossy(&text.inner.utf16[a as usize..b as usize]))
}

pub fn span_at(
    doc: &Document,
    page: u32,
    x: f64,
    y: f64,
    unit: TextUnit,
    nearest: bool,
    load: bool,
) -> Option<TextSpan> {
    let text = loaded(doc, page, load)?;
    let offset = text.hit(x, y, nearest)?;
    let range = match unit {
        TextUnit::Character => TextRange { start: offset, end: offset },
        TextUnit::Word => around(&text, offset, x, y, PageText::word),
        TextUnit::Line => around(&text, offset, x, y, PageText::line),
    };
    Some(TextSpan { start: TextPosition { page, offset: range.start }, end: TextPosition { page, offset: range.end } })
}

/// The unit (word or line) holding the character under the point: the caret offset is after
/// that character when the point is in its right half, which would give the next unit.
fn around(text: &PageText, offset: u32, x: f64, y: f64, unit: fn(&PageText, u32) -> TextRange) -> TextRange {
    let after = unit(text, offset);
    if offset == 0 {
        return after;
    }
    let before = unit(text, offset - 1);
    if text.quads(before.start, before.end).iter().any(|q| quad_contains(q, x, y)) || after.end == after.start {
        before
    } else {
        after
    }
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
    (start.page..=last_page(doc, end)).all(|page| doc.texts.get(page).is_some())
}

pub async fn text_loading(
    doc: &Document,
    span: TextSpan,
    cancel: Option<Arc<CancelToken>>,
) -> Result<String, CoreError> {
    let (start, end) = ordered(span);
    let last = last_page(doc, end);
    let mut parts = Vec::new();
    if start.page <= last {
        for page in start.page..=last {
            let text = doc.text(page, Lane::Interactive, cancel.clone()).await?;
            parts.push(query(String::new(), || part_text(&text, start, end, page)));
        }
    }
    Ok(parts.join("\n"))
}

pub fn quads(doc: &Document, span: TextSpan, first: u32, last: u32) -> Vec<PageQuads> {
    let (start, end) = ordered(span);
    let (from, to) = (first.max(start.page), last.min(last_page(doc, end)));
    if from > to {
        return Vec::new();
    }
    (from..=to)
        .filter_map(|page| {
            let text = doc.texts.get(page)?;
            let (a, b) = part(start, end, page, text.inner.utf16_len())?;
            let quads = text.quads(a, b);
            (!quads.is_empty()).then_some(PageQuads { page, quads })
        })
        .collect()
}

pub fn range_on_page(doc: &Document, span: TextSpan, page: u32) -> Option<TextRange> {
    let (start, end) = ordered(span);
    let (a, b) = part(start, end, page, doc.texts.get(page)?.inner.utf16_len())?;
    Some(TextRange { start: a, end: b })
}

/// Between two pages lies one line break; a page whose text isn't loaded counts as empty.
pub fn moved(doc: &Document, position: TextPosition, by: i64) -> Option<TextPosition> {
    let count = doc.page_count();
    if position.page >= count {
        return None;
    }
    let mut page = position.page;
    let mut offset = i64::from(position.offset.min(len(doc, page))).checked_add(by)?;
    while offset > i64::from(len(doc, page)) {
        offset -= i64::from(len(doc, page)) + 1;
        page += 1;
        if page >= count {
            return None;
        }
    }
    while offset < 0 {
        page = page.checked_sub(1)?;
        offset += i64::from(len(doc, page)) + 1;
    }
    Some(TextPosition { page, offset: offset as u32 })
}

pub fn offset_between(doc: &Document, from: TextPosition, to: TextPosition) -> i64 {
    let (lower, upper) = if to < from { (to, from) } else { (from, to) };
    let at = |p: TextPosition| i64::from(p.offset.min(len(doc, p.page)));
    let count = if lower.page == upper.page {
        at(upper) - at(lower)
    } else {
        let middle: i64 =
            (lower.page + 1..upper.page.min(doc.page_count())).map(|page| i64::from(len(doc, page))).sum();
        i64::from(len(doc, lower.page)) - at(lower) + middle + i64::from(upper.page - lower.page) + at(upper)
    };
    if to < from { -count } else { count }
}

pub fn end_of_page(doc: &Document, page: u32) -> TextPosition {
    TextPosition { page, offset: doc.texts.get(page).map_or(END, |text| text.inner.utf16_len()) }
}

/// A line at the edge of the character after the position, or the trailing edge of the one
/// before it at the end of a line.
pub fn caret(doc: &Document, position: TextPosition) -> Option<Quad> {
    let text = doc.texts.get(position.page)?;
    let (offset, len) = (position.offset, text.inner.utf16_len());
    let leading = if offset < len { text.quads(offset, offset + 1).first().copied() } else { None };
    if let Some(q) = leading {
        return Some(Quad { x1: q.x0, y1: q.y0, x2: q.x3, y2: q.y3, ..q });
    }
    let at = offset.min(len);
    let trailing = if at > 0 { text.quads(at - 1, at).last().copied() } else { None };
    trailing.map(|q| Quad { x0: q.x1, y0: q.y1, x3: q.x2, y3: q.y2, ..q })
}
