//! Page text with geometry, on top of hayro-interpret's `Device` trait, and the queries the
//! selection UI needs (hit, word, line, rects).
//!
//! Coordinates are PDF user space (unrotated, y up, not crop-relative): the page is interpreted
//! with an identity initial transform.
//!
//! The rules (line grouping, spaces, ligatures, RTL, whitespace collapse, dropping unmapped
//! glyphs) are pinned by tests/text.rs on the fetched test PDFs. Whitespace at either end of
//! a line is dropped, so search can read each line break as one space.

use hayro::hayro_interpret::font::{Glyph, GlyphRun};
use hayro::hayro_interpret::hayro_cmap::{BfString, WritingMode};
use hayro::hayro_interpret::kurbo::{Affine, BezPath, Point, Rect, Vec2};
use hayro::hayro_interpret::{
    BlendMode, ClipPath, Context, Device, DrawMode, DrawProps, Image, ImageDrawProps, InterpreterCache,
    InterpreterSettings, RenderContent, SoftMask, interpret_page,
};
use hayro::hayro_syntax::page::Page;

use crate::types::{ITEM_INVISIBLE, ITEM_NEWLINE, ITEM_SYNTHETIC, QuadF, RectF, TextItem, TextLine};

/// hayro exposes no font ascent/descent, so glyph boxes use typical values (in em).
const ASCENT: f64 = 0.75;
const DESCENT: f64 = -0.22;

/// One glyph as it came out of the content stream.
struct RawGlyph {
    text: String,
    /// bl, br, tr, tl.
    quad: [Point; 4],
    origin: Point,
    /// Origin + advance: where the next glyph would start.
    end: Point,
    /// Unit vector along the baseline.
    dir: Vec2,
    /// Font size in user space.
    size: f64,
    invisible: bool,
}

#[derive(Default)]
struct Collector {
    glyphs: Vec<RawGlyph>,
    last_fill: Option<(usize, Affine)>,
}

impl<'a> Device<'a> for Collector {
    fn draw_path(&mut self, _: &BezPath, _: DrawProps<'a>, _: &DrawMode) {}
    fn push_clip_path(&mut self, _: &ClipPath) {}
    fn push_transparency_group(&mut self, _: f32, _: Option<SoftMask<'a>>, _: BlendMode, _: bool, _: bool) {}
    fn draw_image(&mut self, _: Image<'a, '_>, _: ImageDrawProps<'a>) {}
    fn pop_clip(&mut self) {}
    fn pop_transparency_group(&mut self) {}

    fn draw_glyph_run(&mut self, run: &GlyphRun<'_, 'a>, props: DrawProps<'a>, mode: &DrawMode) {
        let glyphs = run.glyphs();
        if glyphs.is_empty() {
            return;
        }
        // Text render mode FillStroke calls the device twice (fill, then stroke) with the same run.
        let signature = (glyphs.len(), props.transform * glyphs[0].transform());
        if matches!(mode, DrawMode::Stroke(_)) && self.last_fill == Some(signature) {
            return;
        }
        self.last_fill = if matches!(mode, DrawMode::Fill(_)) { Some(signature) } else { None };
        let invisible = matches!(mode, DrawMode::Invisible);
        let vertical = matches!(run.writing_mode(), WritingMode::Vertical);

        for g in glyphs {
            // Glyphs that cannot be mapped to Unicode are left out.
            let text: String = match g.as_unicode() {
                Some(BfString::Char(c)) => c.to_string(),
                Some(BfString::String(s)) => s,
                None => continue,
            };
            let text: String = text.chars().filter(|&c| c != '\u{FFFD}' && (!c.is_control() || c == '\t')).collect();
            if text.is_empty() {
                continue;
            }
            // Glyph space: 1000 units per em, origin at the pen position.
            let t = props.transform * g.transform();
            let advance = match &**g {
                Glyph::Outline(o) => o.advance_width(),
                Glyph::Type3(t3) => t3.advance_width(),
            }
            .filter(|w| w.is_finite() && *w > 0.0)
            .unwrap_or(500.0) as f64;
            let (quad, end) = if vertical {
                // Vertical writing: the origin is the top centre of the glyph cell.
                let q = [
                    t * Point::new(-500.0, -1000.0),
                    t * Point::new(500.0, -1000.0),
                    t * Point::new(500.0, 0.0),
                    t * Point::new(-500.0, 0.0),
                ];
                (q, t * Point::new(0.0, -1000.0))
            } else {
                let q = [
                    t * Point::new(0.0, DESCENT * 1000.0),
                    t * Point::new(advance, DESCENT * 1000.0),
                    t * Point::new(advance, ASCENT * 1000.0),
                    t * Point::new(0.0, ASCENT * 1000.0),
                ];
                (q, t * Point::new(advance, 0.0))
            };
            if !quad.iter().all(|p| p.x.is_finite() && p.y.is_finite()) {
                continue;
            }
            let origin = t * Point::ZERO;
            let em = t * Point::new(0.0, 1000.0) - origin;
            let mut dir = end - origin;
            if dir.hypot() < 1e-9 {
                dir = (t * Point::new(1000.0, 0.0)) - origin;
            }
            let dir = if dir.hypot() > 1e-9 { dir / dir.hypot() } else { Vec2::new(1.0, 0.0) };
            self.glyphs.push(RawGlyph { text, quad, origin, end, dir, size: em.hypot(), invisible });
        }
    }
}

fn collect_glyphs<'a>(page: &Page<'a>, cache: &InterpreterCache<'a>) -> Vec<RawGlyph> {
    // Annotation appearance streams are not page text.
    let settings = InterpreterSettings { render_content: RenderContent::PAGE, ..Default::default() };
    let bbox = page.media_box();
    let mut ctx = Context::new(Affine::IDENTITY, Rect::new(bbox.x0, bbox.y0, bbox.x1, bbox.y1), cache, page.xref(), settings);
    let mut collector = Collector::default();
    interpret_page(page, &mut ctx, &mut collector);
    collector.glyphs
}

/// Extracted text of one page: immutable, shared by readers on any thread.
#[derive(Default)]
pub struct TextPage {
    pub utf16: Vec<u16>,
    pub items: Vec<TextItem>,
    pub lines: Vec<TextLine>,
    /// The character of each item.
    chars: Vec<char>,
}

struct Item {
    ch: char,
    quad: [Point; 4],
    line: u32,
    flags: u16,
}

pub fn extract_page<'a>(page: &Page<'a>, cache: &InterpreterCache<'a>) -> TextPage {
    let mut glyphs = collect_glyphs(page, cache);
    // Drop text whose centre lies outside the visible (crop ∩ media) box.
    let crop = page.intersected_crop_box();
    glyphs.retain(|g| {
        let b = quad_bounds(&g.quad);
        let (x, y) = ((b.x0 + b.x1) / 2.0, (b.y0 + b.y1) / 2.0);
        x >= crop.x0 && x <= crop.x1 && y >= crop.y0 && y <= crop.y1
    });
    let mut items = build_items(&glyphs);
    reorder_rtl(&mut items);
    finish(items)
}

fn along(dir: Vec2, v: Vec2) -> f64 {
    dir.x * v.x + dir.y * v.y
}

fn perp(dir: Vec2, v: Vec2) -> f64 {
    dir.x * v.y - dir.y * v.x
}

fn lerp(a: Point, b: Point, t: f64) -> Point {
    Point::new(a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t)
}

/// Latin presentation-form ligatures, expanded to their letters.
fn expand_ligature(c: char) -> Option<&'static str> {
    Some(match c {
        '\u{FB00}' => "ff",
        '\u{FB01}' => "fi",
        '\u{FB02}' => "fl",
        '\u{FB03}' => "ffi",
        '\u{FB04}' => "ffl",
        '\u{FB05}' | '\u{FB06}' => "st",
        _ => return None,
    })
}

/// Groups glyphs (content-stream order) into lines and inserts spaces and newlines.
fn build_items(glyphs: &[RawGlyph]) -> Vec<Item> {
    let n = glyphs.len();
    // Does glyph i continue the line of glyph i-1, and with what gap (in em)?
    let mut continues = vec![false; n];
    let mut gaps = vec![0.0f64; n];
    for i in 1..n {
        let (p, g) = (&glyphs[i - 1], &glyphs[i]);
        let size = p.size.max(g.size).max(1e-3);
        let d = g.origin - p.end;
        let gap = along(p.dir, d);
        continues[i] = along(p.dir, g.dir) > 0.95 && perp(p.dir, d).abs() < 0.5 * size && gap > -0.5 * size;
        gaps[i] = gap / size;
    }
    let starts_ws = |g: &RawGlyph| g.text.chars().next().is_some_and(char::is_whitespace);
    let ends_ws = |g: &RawGlyph| g.text.chars().last().is_some_and(char::is_whitespace);

    let mut items: Vec<Item> = Vec::with_capacity(n + n / 4);
    let mut line: u32 = 0;
    let mut i = 0;
    while i < n {
        let mut j = i + 1;
        while j < n && continues[j] {
            j += 1;
        }
        // glyphs[i..j] are one line. The typical letter gap handles letter-spaced text (Tc).
        let mut letter_gaps: Vec<f64> =
            (i + 1..j).filter(|&k| !ends_ws(&glyphs[k - 1]) && !starts_ws(&glyphs[k])).map(|k| gaps[k]).collect();
        let typical = if letter_gaps.len() >= 4 {
            letter_gaps.sort_by(f64::total_cmp);
            letter_gaps[letter_gaps.len() / 2].clamp(0.0, 1.0)
        } else {
            0.0
        };
        let broke = if let Some(last) = items.last() {
            // Line break: a zero-width box at the end of the previous line.
            let q = last.quad;
            items.push(Item { ch: '\n', quad: [q[1], q[1], q[2], q[2]], line, flags: ITEM_NEWLINE as u16 });
            line += 1;
            true
        } else {
            false
        };
        let line_start = items.len();
        for k in i..j {
            let g = &glyphs[k];
            let flags = if g.invisible { ITEM_INVISIBLE as u16 } else { 0 };
            if k > i {
                let p = &glyphs[k - 1];
                if gaps[k] > typical + 0.15 && !ends_ws(p) && !starts_ws(g) {
                    let q = [p.quad[1], g.quad[0], g.quad[3], p.quad[2]];
                    items.push(Item { ch: ' ', quad: q, line, flags: flags | ITEM_SYNTHETIC as u16 });
                }
            }
            let mut chars: Vec<char> = Vec::with_capacity(g.text.len());
            for c in g.text.chars() {
                match expand_ligature(c) {
                    Some(s) => chars.extend(s.chars()),
                    None => chars.push(c),
                }
            }
            // Multi-character glyphs ("fi", "ffl") share the glyph box evenly.
            let m = chars.len() as f64;
            for (e, &c) in chars.iter().enumerate() {
                let (t0, t1) = (e as f64 / m, (e + 1) as f64 / m);
                let quad = [
                    lerp(g.quad[0], g.quad[1], t0),
                    lerp(g.quad[0], g.quad[1], t1),
                    lerp(g.quad[3], g.quad[2], t1),
                    lerp(g.quad[3], g.quad[2], t0),
                ];
                if c.is_whitespace() {
                    // Tabs become spaces and a run of whitespace one space.
                    if let Some(last) = items.last_mut()
                        && last.line == line
                        && last.ch == ' '
                    {
                        last.quad = [last.quad[0], quad[1], quad[2], last.quad[3]];
                        continue;
                    }
                    items.push(Item { ch: ' ', quad, line, flags });
                } else {
                    items.push(Item { ch: c, quad, line, flags });
                }
            }
        }
        // No whitespace at either end of a line, so reading "\n" as a space never doubles one;
        // a line of nothing but whitespace disappears with its line break.
        while items.len() > line_start && items.last().is_some_and(|it| it.ch == ' ') {
            items.pop();
        }
        let leading = items[line_start..].iter().take_while(|it| it.ch == ' ').count();
        items.drain(line_start..line_start + leading);
        if items.len() == line_start && broke {
            items.pop();
            line -= 1;
        }
        i = j;
    }
    items
}

fn is_rtl(c: char) -> bool {
    matches!(c as u32, 0x0590..=0x08FF | 0xFB1D..=0xFDFF | 0xFE70..=0xFEFF | 0x10800..=0x10FFF | 0x1E800..=0x1EFFF)
}

/// Producers draw right-to-left scripts in visual order. Turn each RTL run within a line back
/// into logical order; spaces and punctuation between RTL chars belong
/// to the run.
fn reorder_rtl(items: &mut [Item]) {
    if !items.iter().any(|i| is_rtl(i.ch)) {
        return;
    }
    let n = items.len();
    let mut k = 0;
    while k < n {
        if !is_rtl(items[k].ch) {
            k += 1;
            continue;
        }
        let line = items[k].line;
        let mut end = k;
        let mut m = k + 1;
        while m < n && items[m].line == line && items[m].ch != '\n' {
            let c = items[m].ch;
            if is_rtl(c) {
                end = m;
            } else if c.is_alphanumeric() {
                break;
            }
            m += 1;
        }
        items[k..=end].reverse();
        k = end + 1;
    }
}

fn to_quad(q: &[Point; 4]) -> QuadF {
    QuadF {
        x0: q[0].x as f32,
        y0: q[0].y as f32,
        x1: q[1].x as f32,
        y1: q[1].y as f32,
        x2: q[2].x as f32,
        y2: q[2].y as f32,
        x3: q[3].x as f32,
        y3: q[3].y as f32,
    }
}

fn quad_bounds(q: &[Point; 4]) -> Rect {
    Rect::from_points(q[0], q[1]).union_pt(q[2]).union_pt(q[3])
}

fn quad_rect(q: &QuadF) -> RectF {
    RectF {
        x0: q.x0.min(q.x1).min(q.x2).min(q.x3),
        y0: q.y0.min(q.y1).min(q.y2).min(q.y3),
        x1: q.x0.max(q.x1).max(q.x2).max(q.x3),
        y1: q.y0.max(q.y1).max(q.y2).max(q.y3),
    }
}

fn union(a: RectF, b: RectF) -> RectF {
    RectF { x0: a.x0.min(b.x0), y0: a.y0.min(b.y0), x1: a.x1.max(b.x1), y1: a.y1.max(b.y1) }
}

/// UTF-16 offsets and the line table.
fn finish(items: Vec<Item>) -> TextPage {
    let mut page = TextPage {
        utf16: Vec::with_capacity(items.len()),
        items: Vec::with_capacity(items.len()),
        lines: Vec::new(),
        chars: Vec::with_capacity(items.len()),
    };
    let mut buf = [0u16; 2];
    for it in &items {
        let start = page.utf16.len() as u32;
        let units = it.ch.encode_utf16(&mut buf);
        page.utf16.extend_from_slice(units);
        page.items.push(TextItem {
            utf16_start: start,
            utf16_len: units.len() as u16,
            flags: it.flags,
            line: it.line,
            quad: to_quad(&it.quad),
        });
        page.chars.push(it.ch);
    }
    let mut first = 0usize;
    while first < page.items.len() {
        let line = page.items[first].line;
        let mut end = first;
        let mut bounds: Option<RectF> = None;
        while end < page.items.len() && page.items[end].line == line {
            let it = &page.items[end];
            if it.flags & ITEM_NEWLINE as u16 == 0 {
                let r = quad_rect(&it.quad);
                bounds = Some(bounds.map_or(r, |b| union(b, r)));
            }
            end += 1;
        }
        page.lines.push(TextLine {
            item_first: first as u32,
            item_count: (end - first) as u32,
            bounds: bounds.unwrap_or(RectF { x0: 0.0, y0: 0.0, x1: 0.0, y1: 0.0 }),
        });
        first = end;
    }
    page
}

fn is_newline(it: &TextItem) -> bool {
    it.flags & ITEM_NEWLINE as u16 != 0
}

fn quad_contains(q: &QuadF, x: f32, y: f32) -> bool {
    let p = [(q.x0, q.y0), (q.x1, q.y1), (q.x2, q.y2), (q.x3, q.y3)];
    let mut sign = 0f32;
    for k in 0..4 {
        let (ax, ay) = p[k];
        let (bx, by) = p[(k + 1) % 4];
        let cross = (bx - ax) * (y - ay) - (by - ay) * (x - ax);
        if cross != 0.0 {
            if sign != 0.0 && cross.signum() != sign {
                return false;
            }
            sign = cross.signum();
        }
    }
    sign != 0.0
}

impl TextPage {
    pub fn utf16_len(&self) -> u32 {
        self.utf16.len() as u32
    }

    /// The item holding the UTF-16 unit at `offset`; the last item at or past the end.
    fn item_at(&self, offset: u32) -> Option<usize> {
        if self.items.is_empty() {
            return None;
        }
        let i = self.items.partition_point(|it| it.utf16_start + it.utf16_len as u32 <= offset);
        Some(i.min(self.items.len() - 1))
    }

    /// Caret offset for a user-space point: the item under the point, or with `nearest` the
    /// nearest one, among the lines overlapping the nearest line horizontally, by distance to its
    /// line centre, then horizontally; before or after it by its mid-point along the line direction.
    pub fn hit(&self, x: f32, y: f32, nearest: bool) -> Option<u32> {
        let under = self.items.iter().position(|it| !is_newline(it) && quad_contains(&it.quad, x, y));
        let index = match under {
            Some(i) => i,
            None if !nearest => return None,
            None => {
                let mut near: Option<(f32, RectF)> = None;
                for l in &self.lines {
                    let b = l.bounds;
                    let ex = (b.x0 - x).max(x - b.x1).max(0.0);
                    let ey = (b.y0 - y).max(y - b.y1).max(0.0);
                    let d = ex * ex + ey * ey;
                    if near.is_none_or(|(nd, _)| d < nd) {
                        near = Some((d, b));
                    }
                }
                let n = near?.1;
                let mut best: Option<(f32, f32, usize)> = None;
                for (i, it) in self.items.iter().enumerate() {
                    let l = self.lines[it.line as usize].bounds;
                    if is_newline(it) || l.x1 < n.x0 || l.x0 > n.x1 {
                        continue;
                    }
                    let b = quad_rect(&it.quad);
                    // Outside the box: distance to its centre line, so a point between two lines
                    // goes to the nearer line even when the font sizes differ.
                    let dy = if y < b.y0 || y > b.y1 { (y - (b.y0 + b.y1) / 2.0).abs() } else { 0.0 };
                    let dx = if x < b.x0 {
                        b.x0 - x
                    } else if x > b.x1 {
                        x - b.x1
                    } else {
                        0.0
                    };
                    if best.is_none_or(|(by, bx, _)| (dy, dx) < (by, bx)) {
                        best = Some((dy, dx, i));
                    }
                }
                best?.2
            }
        };
        let it = &self.items[index];
        let q = &it.quad;
        let (mx, my) = ((q.x0 + q.x1 + q.x2 + q.x3) / 4.0, (q.y0 + q.y1 + q.y2 + q.y3) / 4.0);
        let (dx, dy) = (q.x1 - q.x0, q.y1 - q.y0);
        let after = if dx.abs() + dy.abs() > 1e-6 { (x - mx) * dx + (y - my) * dy > 0.0 } else { x > mx };
        Some(it.utf16_start + if after { it.utf16_len as u32 } else { 0 })
    }

    /// [start, end) of the word containing `offset`: a run of letters and digits (with ' or ’
    /// between letters); whitespace or punctuation is a word of its own.
    pub fn word(&self, offset: u32) -> (u32, u32) {
        let Some(i) = self.item_at(offset) else { return (offset.min(self.utf16_len()), offset.min(self.utf16_len())) };
        let n = self.items.len();
        let is_word = |k: usize| {
            let c = self.chars[k];
            c.is_alphanumeric()
                || ((c == '\'' || c == '\u{2019}')
                    && k > 0
                    && k + 1 < n
                    && self.chars[k - 1].is_alphabetic()
                    && self.chars[k + 1].is_alphabetic())
        };
        let (mut s, mut e) = (i, i);
        if is_word(i) {
            while s > 0 && is_word(s - 1) {
                s -= 1;
            }
            while e + 1 < n && is_word(e + 1) {
                e += 1;
            }
        }
        (self.items[s].utf16_start, self.items[e].utf16_start + self.items[e].utf16_len as u32)
    }

    /// [start, end) of the line containing `offset`, without its trailing newline.
    pub fn line_range(&self, offset: u32) -> (u32, u32) {
        let Some(i) = self.item_at(offset) else { return (offset.min(self.utf16_len()), offset.min(self.utf16_len())) };
        let line = &self.lines[self.items[i].line as usize];
        let first = &self.items[line.item_first as usize];
        let mut last = (line.item_first + line.item_count - 1) as usize;
        if is_newline(&self.items[last]) && last > line.item_first as usize {
            last -= 1;
        }
        let last = &self.items[last];
        if is_newline(last) {
            return (last.utf16_start, last.utf16_start);
        }
        (first.utf16_start, last.utf16_start + last.utf16_len as u32)
    }

    /// One quad per line touched by [start, end), newlines skipped. Axis-aligned lines give the
    /// bounding rect of the touched items; rotated lines a quad from the first item's left edge
    /// to the last item's right edge.
    pub fn rects(&self, start: u32, end: u32) -> Vec<QuadF> {
        let mut out = Vec::new();
        if start >= end {
            return out;
        }
        let first = self.items.partition_point(|it| it.utf16_start + it.utf16_len as u32 <= start);
        let mut k = first;
        while k < self.items.len() && self.items[k].utf16_start < end {
            let line = self.items[k].line;
            let mut run: Option<(usize, usize)> = None;
            while k < self.items.len() && self.items[k].utf16_start < end && self.items[k].line == line {
                if !is_newline(&self.items[k]) {
                    run = Some(run.map_or((k, k), |(a, _)| (a, k)));
                }
                k += 1;
            }
            let Some((a, b)) = run else { continue };
            let (qa, qb) = (&self.items[a].quad, &self.items[b].quad);
            let (dx, dy) = (qa.x1 - qa.x0, qa.y1 - qa.y0);
            let axis_aligned = dy.abs() <= 1e-3 * dx.abs() || dx.abs() <= 1e-3 * dy.abs();
            if axis_aligned {
                let r = (a..=b).map(|i| quad_rect(&self.items[i].quad)).reduce(union).unwrap();
                out.push(QuadF { x0: r.x0, y0: r.y0, x1: r.x1, y1: r.y0, x2: r.x1, y2: r.y1, x3: r.x0, y3: r.y1 });
            } else {
                out.push(QuadF { x0: qa.x0, y0: qa.y0, x1: qb.x1, y1: qb.y1, x2: qb.x2, y2: qb.y2, x3: qa.x3, y3: qa.y3 });
            }
        }
        out
    }
}
