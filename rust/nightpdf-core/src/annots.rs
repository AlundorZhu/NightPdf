//! Fallback appearances for annotations without a usable `/AP /N` (hayro draws only appearance
//! streams): text markup, ink, shapes, lines and link borders, drawn in user space into the
//! tile's render context after the page.

use hayro::hayro_interpret::util::RectExt;
use hayro::hayro_syntax::object::{Array, Dict, Name, Object, Rect as PdfRect, Stream};
use hayro::hayro_syntax::page::Page;
use hayro::kurbo::{Affine, BezPath, Cap, Circle, Ellipse, Join, Point, Rect, Shape, Stroke, Vec2};
use hayro::vello_cpu::RenderContext;
use hayro::vello_cpu::color::{AlphaColor, Srgb};
use hayro::vello_cpu::peniko::{BlendMode, Compose, Fill, Mix};

const HIDDEN: u32 = 1 << 1;
const PRINT: u32 = 1 << 2;
const NO_VIEW: u32 = 1 << 5;
/// Coordinates read per annotation (ink lists, vertices, quads); the rest is ignored.
const MAX_NUMBERS: usize = 200_000;
const MAX_WIDTH: f64 = 1000.0;
/// hayro's own stroke guards: dashes shorter than this (device px) are drawn solid, and strokes
/// are at least `MIN_DEVICE_WIDTH` wide.
const MIN_DASH_PERIOD: f64 = 0.1;
const MIN_DEVICE_WIDTH: f64 = 1.0;
/// kurbo cuts the whole path into dashes on every tile; past this many it is drawn solid.
const MAX_DASHES: f64 = 100_000.0;

const BLACK: [f32; 3] = [0.0, 0.0, 0.0];
const YELLOW: [f32; 3] = [1.0, 1.0, 0.0];

/// Draws every visible annotation of `page` (with `print`, every printed one) that hayro left
/// out because it has no appearance stream. `transform` maps user space to the tile's pixels,
/// as for the page itself.
pub fn paint_fallbacks(page: &Page<'_>, ctx: &mut RenderContext, transform: Affine, print: bool) {
    let Some(annots) = page.raw().get::<Array<'_>>(b"Annots") else { return };
    let mut clipped = false;
    for annot in annots.filter_iter::<Dict<'_>>() {
        let flags = annot.get::<u32>(b"F").unwrap_or(0);
        let skipped = if print { flags & HIDDEN != 0 || flags & PRINT == 0 } else { flags & (HIDDEN | NO_VIEW) != 0 };
        if skipped || has_appearance(&annot) {
            continue;
        }
        let Some(subtype) = annot.get::<Name<'_>>(b"Subtype") else { continue };
        if !clipped {
            // Same clean state and crop clip the page was drawn with.
            ctx.take_current_state();
            ctx.reset_mask();
            ctx.reset_filter_effect();
            ctx.set_transform(transform);
            ctx.push_clip_rect(&page.intersected_crop_box().to_kurbo());
            clipped = true;
        }
        paint(ctx, &annot, &subtype, transform);
    }
    if clipped {
        ctx.pop_clip();
    }
}

/// Mirrors hayro-interpret's choice: `/N` is a stream, or a state dictionary with a stream for
/// `/AS` (or `/Off`), and the stream has the `/BBox` hayro needs to draw it.
fn has_appearance(annot: &Dict<'_>) -> bool {
    let Some(normal) = annot.get::<Dict<'_>>(b"AP").and_then(|ap| ap.get::<Object<'_>>(b"N")) else {
        return false;
    };
    let stream = match normal {
        Object::Stream(stream) => Some(stream),
        Object::Dict(states) => annot
            .get::<Name<'_>>(b"AS")
            .and_then(|state| states.get::<Stream<'_>>(&*state))
            .or_else(|| states.get::<Stream<'_>>(b"Off")),
        _ => None,
    };
    stream.is_some_and(|s| s.dict().get::<[f32; 4]>(b"BBox").is_some())
}

fn paint(ctx: &mut RenderContext, a: &Dict<'_>, subtype: &[u8], transform: Affine) {
    let opacity = a.get::<f32>(b"CA").filter(|v| v.is_finite()).unwrap_or(1.0).clamp(0.0, 1.0);
    if opacity <= 0.0 {
        return;
    }
    let rect = a.get::<PdfRect>(b"Rect").map(|r| Rect::new(r.x0, r.y0, r.x1, r.y1).abs()).filter(finite_rect);
    match subtype {
        b"Highlight" => {
            let Some(color) = colour(a, b"C", Some(YELLOW)) else { return };
            let quads = quads(a, rect);
            if quads.is_empty() {
                return;
            }
            // Multiply keeps the text under the highlight readable; one layer so overlapping
            // quads of one annotation do not darken twice.
            ctx.push_layer(None, Some(BlendMode::new(Mix::Multiply, Compose::SrcOver)), Some(opacity), None, None);
            ctx.set_transform(transform);
            ctx.set_paint(paint_colour(color));
            ctx.set_fill_rule(Fill::NonZero);
            for q in &quads {
                ctx.fill_path(&q.polygon());
            }
            ctx.pop_layer();
        }
        b"Underline" | b"StrikeOut" | b"Squiggly" => {
            let Some(color) = colour(a, b"C", Some(BLACK)) else { return };
            let quads = quads(a, rect);
            layered(ctx, opacity, |ctx| {
                ctx.set_transform(transform);
                ctx.set_paint(paint_colour(color));
                for q in &quads {
                    let h = q.up.hypot();
                    if h <= 0.0 {
                        continue;
                    }
                    let up = q.up / h;
                    let (path, width) = match subtype {
                        b"Underline" => (q.line_at(h / 7.0), h / 14.0),
                        b"StrikeOut" => (q.line_at(h / 2.0), h / 14.0),
                        _ => (q.zigzag(up, h / 7.0), h / 28.0),
                    };
                    let stroke = Stroke::new(width).with_caps(Cap::Butt).with_join(Join::Miter);
                    ctx.set_stroke(device_stroke(stroke, transform, &path));
                    ctx.stroke_path(&path);
                }
            });
        }
        b"Ink" => {
            let Some(color) = colour(a, b"C", Some(BLACK)) else { return };
            let Some(stroke) = border(a, 1.0).map(|s| s.with_caps(Cap::Round).with_join(Join::Round)) else { return };
            let Some(list) = a.get::<Array<'_>>(b"InkList") else { return };
            let (mut path, mut centres) = (BezPath::new(), Vec::new());
            let mut budget = MAX_NUMBERS;
            for stroke_points in list.filter_iter::<Array<'_>>() {
                let points = points(&stroke_points, &mut budget);
                match points.as_slice() {
                    [] => {}
                    // A single point is a dot (strokers drop zero-length segments).
                    [p] => centres.push(*p),
                    [first, rest @ ..] => {
                        path.move_to(*first);
                        for p in rest {
                            path.line_to(*p);
                        }
                    }
                }
            }
            let stroke = device_stroke(stroke, transform, &path);
            let mut dots = BezPath::new();
            for c in centres {
                dots.extend(Circle::new(c, stroke.width / 2.0).path_elements(0.01));
            }
            layered(ctx, opacity, |ctx| {
                ctx.set_transform(transform);
                ctx.set_paint(paint_colour(color));
                ctx.set_stroke(stroke);
                if !path.elements().is_empty() {
                    ctx.stroke_path(&path);
                }
                if !dots.elements().is_empty() {
                    ctx.set_fill_rule(Fill::NonZero);
                    ctx.fill_path(&dots);
                }
            });
        }
        b"Line" => {
            let Some(color) = colour(a, b"C", Some(BLACK)) else { return };
            let Some(stroke) = border(a, 1.0) else { return };
            let Some(l) = a.get::<Array<'_>>(b"L") else { return };
            let points = points(&l, &mut 4);
            if let [p0, p1] = points[..] {
                let mut path = BezPath::new();
                path.move_to(p0);
                path.line_to(p1);
                stroke_path(ctx, transform, opacity, color, stroke, &path);
            }
        }
        b"Square" | b"Circle" => {
            let Some(rect) = rect else { return };
            let line = colour(a, b"C", Some(BLACK)).zip(border(a, 1.0));
            let width = line.as_ref().map_or(0.0, |(_, s)| s.width);
            let inner = rect.inset(-rect_differences(a)).inset(-width / 2.0);
            if inner.width() <= 0.0 || inner.height() <= 0.0 {
                return;
            }
            let path = if subtype == b"Square" { inner.to_path(0.1) } else { Ellipse::from_rect(inner).to_path(0.01) };
            shape(ctx, transform, opacity, colour(a, b"IC", None), line, &path);
        }
        b"Polygon" | b"PolyLine" => {
            let Some(v) = a.get::<Array<'_>>(b"Vertices") else { return };
            let points = points(&v, &mut { MAX_NUMBERS });
            let [first, rest @ ..] = points.as_slice() else { return };
            let mut path = BezPath::new();
            path.move_to(*first);
            for p in rest {
                path.line_to(*p);
            }
            let closed = subtype == b"Polygon";
            if closed {
                path.close_path();
            }
            let fill = if closed { colour(a, b"IC", None) } else { None };
            let line = colour(a, b"C", Some(BLACK)).zip(border(a, 1.0));
            shape(ctx, transform, opacity, fill, line, &path);
        }
        b"Link" => {
            let Some(rect) = rect else { return };
            // Only an explicit border (default width 0): most links rely on viewers drawing none.
            let Some(stroke) = border(a, 0.0) else { return };
            let Some(color) = colour(a, b"C", Some(BLACK)) else { return };
            let path = rect.inset(-stroke.width / 2.0).to_path(0.1);
            stroke_path(ctx, transform, opacity, color, stroke, &path);
        }
        _ => {}
    }
}

/// A text-markup quadrilateral: `origin` = bottom-left in the text's own orientation, `along` =
/// the bottom edge, `up` = the left edge.
struct Quad {
    origin: Point,
    along: Vec2,
    up: Vec2,
}

impl Quad {
    fn polygon(&self) -> BezPath {
        let mut p = BezPath::new();
        p.move_to(self.origin);
        p.line_to(self.origin + self.along);
        p.line_to(self.origin + self.along + self.up);
        p.line_to(self.origin + self.up);
        p.close_path();
        p
    }

    /// The bottom edge raised by `height`.
    fn line_at(&self, height: f64) -> BezPath {
        let lift = self.up * (height / self.up.hypot());
        let mut p = BezPath::new();
        p.move_to(self.origin + lift);
        p.line_to(self.origin + self.along + lift);
        p
    }

    /// A zigzag along the bottom edge between it and `amplitude` above it.
    fn zigzag(&self, up: Vec2, amplitude: f64) -> BezPath {
        let length = self.along.hypot();
        let dir = self.along / length;
        let steps = ((length / amplitude).ceil() as usize).clamp(1, 10_000);
        let step = length / steps as f64;
        let mut p = BezPath::new();
        for i in 0..=steps {
            let at = self.origin + dir * (step * i as f64) + up * if i % 2 == 1 { amplitude } else { 0.0 };
            if i == 0 { p.move_to(at) } else { p.line_to(at) }
        }
        p
    }
}

/// `/QuadPoints` in groups of 8 numbers, else the annotation rectangle. Producers disagree on the
/// corner order: the spec says counter-clockwise from the bottom left (a simple polygon);
/// Acrobat writes top-left, top-right, bottom-left, bottom-right (a bow-tie). Both start with
/// the edge that runs along the text.
fn quads(a: &Dict<'_>, rect: Option<Rect>) -> Vec<Quad> {
    let numbers: Vec<f64> = a
        .get::<Array<'_>>(b"QuadPoints")
        .map(|q| q.iter::<f64>().take(MAX_NUMBERS).collect())
        .unwrap_or_default();
    let mut out: Vec<Quad> = numbers
        .chunks_exact(8)
        .filter(|c| c.iter().all(|v| v.is_finite()))
        .map(|c| {
            let p: Vec<Point> = c.chunks_exact(2).map(|xy| Point::new(xy[0], xy[1])).collect();
            if crosses(p[1], p[2], p[3], p[0]) {
                Quad { origin: p[2], along: p[3] - p[2], up: p[0] - p[2] }
            } else {
                Quad { origin: p[0], along: p[1] - p[0], up: p[3] - p[0] }
            }
        })
        .filter(|q| q.along.hypot() > 0.0)
        .collect();
    if out.is_empty()
        && let Some(r) = rect
    {
        out.push(Quad { origin: Point::new(r.x0, r.y0), along: Vec2::new(r.width(), 0.0), up: Vec2::new(0.0, r.height()) });
    }
    out
}

/// Whether segments a–b and c–d cross.
fn crosses(a: Point, b: Point, c: Point, d: Point) -> bool {
    let side = |p: Point, q: Point, r: Point| (q - p).cross(r - p);
    side(a, b, c) * side(a, b, d) < 0.0 && side(c, d, a) * side(c, d, b) < 0.0
}

/// Pairs of finite numbers, at most `budget` numbers (decremented by what was read).
fn points(array: &Array<'_>, budget: &mut usize) -> Vec<Point> {
    let numbers: Vec<f64> = array.iter::<f64>().take(*budget).collect();
    *budget -= numbers.len();
    numbers
        .chunks_exact(2)
        .filter(|xy| xy[0].is_finite() && xy[1].is_finite())
        .map(|xy| Point::new(xy[0], xy[1]))
        .collect()
}

/// `/C`-style colour: absent → `default`, `[]` → none (transparent), gray, RGB or CMYK.
fn colour(a: &Dict<'_>, key: &[u8], default: Option<[f32; 3]>) -> Option<[f32; 3]> {
    let Some(array) = a.get::<Array<'_>>(key) else { return default };
    let v: Vec<f32> = array.iter::<f32>().take(5).map(|x| if x.is_finite() { x.clamp(0.0, 1.0) } else { 0.0 }).collect();
    match v[..] {
        [g] => Some([g, g, g]),
        [r, g, b] => Some([r, g, b]),
        [c, m, y, k] => Some([(1.0 - c) * (1.0 - k), (1.0 - m) * (1.0 - k), (1.0 - y) * (1.0 - k)]),
        _ => None,
    }
}

fn paint_colour(c: [f32; 3]) -> AlphaColor<Srgb> {
    AlphaColor::new([c[0], c[1], c[2], 1.0])
}

/// The border stroke from `/BS` (width `/W`, default 1; dashed with `/D` when `/S /D`) or
/// `/Border [h v w dash]`; `default_width` when neither is there. None when the width is 0.
fn border(a: &Dict<'_>, default_width: f64) -> Option<Stroke> {
    let (width, dashes) = if let Some(bs) = a.get::<Dict<'_>>(b"BS") {
        let width = bs.get::<f64>(b"W").unwrap_or(1.0);
        let dashed = bs.get::<Name<'_>>(b"S").is_some_and(|s| &*s == b"D");
        let dashes = if dashed { bs.get::<Array<'_>>(b"D").map_or(vec![3.0], |d| numbers(&d)) } else { Vec::new() };
        (width, dashes)
    } else if let Some(b) = a.get::<Array<'_>>(b"Border") {
        let width = b.filter_iter::<f64>().nth(2).unwrap_or(1.0);
        let dashes = b.filter_iter::<Array<'_>>().next().map(|d| numbers(&d)).unwrap_or_default();
        (width, dashes)
    } else {
        (default_width, Vec::new())
    };
    if !(width.is_finite() && width > 0.0) {
        return None;
    }
    let stroke = Stroke::new(width.min(MAX_WIDTH)).with_caps(Cap::Butt).with_join(Join::Miter);
    let valid = dashes.iter().all(|d| d.is_finite() && *d >= 0.0) && dashes.iter().sum::<f64>() > 0.0;
    Some(if valid { stroke.with_dashes(0.0, dashes) } else { stroke })
}

/// `stroke` for `path` drawn through `transform`, with hayro's guards for its own strokes:
/// widened to `MIN_DEVICE_WIDTH`, and solid when the dashes would be sub-pixel or too many.
fn device_stroke(mut stroke: Stroke, transform: Affine, path: &BezPath) -> Stroke {
    // The longest a user-space unit gets on the device (hayro's `max_factor`).
    let c = transform.as_coeffs();
    let scale = Vec2::new(c[0], c[1]).hypot().max(Vec2::new(c[2], c[3]).hypot());
    if !(scale.is_finite() && scale > 0.0) {
        return stroke;
    }
    stroke.width = stroke.width.max(MIN_DEVICE_WIDTH / scale);
    if !stroke.dash_pattern.is_empty() {
        let period: f64 = stroke.dash_pattern.iter().sum();
        if period * scale < MIN_DASH_PERIOD || path.perimeter(1.0) / period > MAX_DASHES {
            stroke.dash_pattern.clear();
        }
    }
    stroke
}

fn numbers(array: &Array<'_>) -> Vec<f64> {
    array.iter::<f64>().take(16).collect()
}

/// `/RD`: insets of the drawn shape inside `/Rect` (left, top, right, bottom).
fn rect_differences(a: &Dict<'_>) -> hayro::kurbo::Insets {
    let v: Vec<f64> = a.get::<Array<'_>>(b"RD").map(|d| d.iter::<f64>().take(4).collect()).unwrap_or_default();
    match v[..] {
        [l, t, r, b] if [l, t, r, b].iter().all(|x| x.is_finite() && *x >= 0.0) => {
            hayro::kurbo::Insets::new(l, b, r, t)
        }
        _ => hayro::kurbo::Insets::uniform(0.0),
    }
}

fn finite_rect(r: &Rect) -> bool {
    [r.x0, r.y0, r.x1, r.y1].iter().all(|v| v.is_finite())
}

/// Runs `draw` inside an opacity layer when the annotation is translucent, so overlapping
/// parts of one annotation do not add up.
fn layered(ctx: &mut RenderContext, opacity: f32, draw: impl FnOnce(&mut RenderContext)) {
    if opacity < 1.0 {
        ctx.push_opacity_layer(opacity);
        draw(ctx);
        ctx.pop_layer();
    } else {
        draw(ctx);
    }
}

fn stroke_path(ctx: &mut RenderContext, transform: Affine, opacity: f32, color: [f32; 3], stroke: Stroke, path: &BezPath) {
    if path.elements().is_empty() {
        return;
    }
    layered(ctx, opacity, |ctx| {
        ctx.set_transform(transform);
        ctx.set_paint(paint_colour(color));
        ctx.set_stroke(device_stroke(stroke, transform, path));
        ctx.stroke_path(path);
    });
}

fn shape(
    ctx: &mut RenderContext,
    transform: Affine,
    opacity: f32,
    fill: Option<[f32; 3]>,
    line: Option<([f32; 3], Stroke)>,
    path: &BezPath,
) {
    if fill.is_none() && line.is_none() {
        return;
    }
    layered(ctx, opacity, |ctx| {
        ctx.set_transform(transform);
        if let Some(fill) = fill {
            ctx.set_paint(paint_colour(fill));
            ctx.set_fill_rule(Fill::NonZero);
            ctx.fill_path(path);
        }
        if let Some((color, stroke)) = line {
            ctx.set_paint(paint_colour(color));
            ctx.set_stroke(device_stroke(stroke, transform, path));
            ctx.stroke_path(path);
        }
    });
}
