//! Where the pages sit and what is on screen: the scroll geometry the iOS and Mac views share.
//! They only translate `Viewport::origin` to and from their scroll views.
//!
//! Document points are the layout's (y down); screen points are document points × `zoom`. The
//! rules are written in column coordinates, where the pages run along y in both layouts: `turned`
//! swaps x and y in the horizontal one (and back).

use std::ops::Range;
use std::sync::Arc;

use crate::api::Destination;
use crate::geometry::{PageBox, Point, Quad, Rect, Size};

const TOP_MARGIN: f64 = 6.0;
const GAP: f64 = 12.0;
const BOTTOM_MARGIN: f64 = 6.0;

/// Jumps put their target this far (screen points) past the start of the unobscured area, so a
/// heading isn't flush under the bar; the saved position is read at the same line.
pub const READING_MARGIN: f64 = 12.0;
/// How much of the document stays in view when it is moved across.
const DRAG_STRIP: f64 = 48.0;
/// The part of a screenful a step leaves to read on from.
const STEP_OVERLAP: f64 = 0.2;
/// Pages laid out beyond those on screen.
const MARGIN_PAGES: usize = 8;
/// The zoom range, relative to the fit.
const ZOOM_RANGE: Range<f64> = 0.1..12.0;
/// A zoom this close to the fit is the fit.
const FIT_TOLERANCE: f64 = 0.01;

/// Where every page sits, in document points.
///
/// Continuous: one column as wide as the widest page, pages centred, with a margin above the
/// first and below the last (`span` is what lies between) and blank padding outside it: as long
/// as the first page before it, as the last after it, so either can be scrolled into the middle
/// of the view. Horizontal: that column turned on its side.
#[derive(Debug, uniffi::Object)]
pub struct Layout {
    horizontal: bool,
    pages: Vec<PageBox>,
    /// Page frames in column coordinates.
    column: Vec<Rect>,
    span: Range<f64>,
    /// The document's size in column coordinates.
    size: Size,
}

#[uniffi::export]
impl Layout {
    pub fn frames(&self) -> Vec<Rect> {
        self.column.iter().map(|&frame| self.turned_rect(frame)).collect()
    }

    pub fn size(&self) -> Size {
        self.turned_size(self.size)
    }

    /// The zoom at which the document fills an area's width (continuous), or every page fits it
    /// whole (horizontal); None when there is nothing to fit.
    pub fn fit(&self, area: Size) -> Option<f64> {
        let area = self.turned_size(area);
        let along = if self.horizontal {
            let longest = self.column.iter().map(Rect::height).fold(0.0, f64::max);
            area.height / longest
        } else {
            f64::INFINITY
        };
        let fit = along.min(area.width / self.size.width);
        (fit.is_finite() && fit > 0.0).then_some(fit)
    }
}

impl Layout {
    pub fn new(pages: Vec<PageBox>, horizontal: bool) -> Self {
        let mut layout = Self { horizontal, pages, column: Vec::new(), span: 0.0..0.0, size: Size::ZERO };
        let length = |v: f64| if v.is_finite() { v.max(0.0) } else { 0.0 };
        let sizes: Vec<Size> =
            layout.pages.iter().map(|p| layout.turned_size(Size::new(length(p.size.width), length(p.size.height)))).collect();
        let (Some(first), Some(last)) = (sizes.first(), sizes.last()) else { return layout };
        let width = sizes.iter().map(|size| size.width).fold(0.0, f64::max);
        let mut y = first.height + TOP_MARGIN;
        for size in &sizes {
            layout.column.push(Rect::from_origin_size(((width - size.width) / 2.0, y), *size));
            y += size.height + GAP;
        }
        layout.span = first.height..y - GAP + BOTTOM_MARGIN;
        layout.size = Size::new(width, layout.span.end + last.height);
        layout
    }

    pub fn frame(&self, page: usize) -> Option<Rect> {
        self.column.get(page).map(|&frame| self.turned_rect(frame))
    }

    pub fn span(&self) -> Range<f64> {
        self.span.clone()
    }

    fn turned(&self, p: Point) -> Point {
        if self.horizontal { Point::new(p.y, p.x) } else { p }
    }

    fn turned_size(&self, s: Size) -> Size {
        if self.horizontal { Size::new(s.height, s.width) } else { s }
    }

    fn turned_rect(&self, r: Rect) -> Rect {
        if self.horizontal { Rect::new(r.y0, r.x0, r.y1, r.x1) } else { r }
    }

    /// The pages that overlap `rect` along the column.
    pub fn pages_in(&self, rect: Rect) -> Range<usize> {
        let rect = self.turned_rect(rect);
        let first = self.column.partition_point(|frame| frame.y1 <= rect.y0);
        let end = self.column.partition_point(|frame| frame.y0 < rect.y1);
        first..end.max(first)
    }

    /// The page nearest a point along the column (the earlier one in the middle of a gap).
    pub fn nearest_page(&self, point: Point) -> Option<usize> {
        let y = self.turned(point).y;
        if self.column.is_empty() || !point.is_finite() {
            return None;
        }
        let page = self.column.partition_point(|frame| frame.y1 < y).min(self.column.len() - 1);
        let nearer_before = page > 0 && y < self.column[page].y0 && y - self.column[page - 1].y1 <= self.column[page].y0 - y;
        Some(if nearer_before { page - 1 } else { page })
    }
}

/// Screen points the bars cover along each edge.
#[derive(Clone, Copy, Debug, Default, PartialEq, uniffi::Record)]
pub struct Insets {
    pub top: f64,
    pub left: f64,
    pub bottom: f64,
    pub right: f64,
}

#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct ZoomLimits {
    pub lowest: f64,
    pub highest: f64,
}

/// A page, and a point on it in its user space.
#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct PagePoint {
    pub page: usize,
    pub point: Point,
}

/// A page to show: its frame, and how far to move its tiles (document points) so that they start
/// on a whole device pixel.
#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct PlacedPage {
    pub page: usize,
    pub frame: Rect,
    pub tile_offset: Point,
}

/// What a view shows of a layout.
#[derive(Clone, Debug, uniffi::Record)]
pub struct Viewport {
    pub layout: Arc<Layout>,
    /// Screen points per document point.
    pub zoom: f64,
    /// The document point at the view's top left corner.
    pub origin: Point,
    /// The view's size in screen points.
    pub size: Size,
    pub insets: Insets,
}

/// The viewport in column coordinates.
struct Column {
    origin: Point,
    size: Size,
    insets: Insets,
}

/// How much of the document stays in view, in screen points, when it is moved across.
#[uniffi::export]
pub fn drag_strip() -> f64 {
    DRAG_STRIP
}

#[uniffi::export]
impl Viewport {
    /// Whether the numbers describe something on screen.
    pub fn is_usable(&self) -> bool {
        let Insets { top, left, bottom, right } = self.insets;
        let positive = [self.zoom, self.size.width, self.size.height].iter().all(|v| v.is_finite() && *v > 0.0);
        positive && self.origin.is_finite() && [top, left, bottom, right].iter().all(|v| v.is_finite()) && !self.layout.pages.is_empty()
    }

    /// The whole view, in document points.
    pub fn visible(&self) -> Rect {
        Rect::from_origin_size(self.origin, self.size / self.zoom)
    }

    /// The part of the view no bar covers, in document points.
    pub fn unobscured(&self) -> Rect {
        let start = self.origin + Point::new(self.insets.left, self.insets.top).to_vec2() / self.zoom;
        Rect::from_origin_size(start, self.content_area() / self.zoom)
    }

    /// The size of the part no bar covers, in screen points.
    pub fn content_area(&self) -> Size {
        let Insets { top, left, bottom, right } = self.insets;
        Size::new((self.size.width - left - right).max(0.0), (self.size.height - top - bottom).max(0.0))
    }

    /// A point of the view (screen points from its top left corner) in the document.
    pub fn document_point(&self, view: Point) -> Point {
        self.origin + view.to_vec2() / self.zoom
    }

    /// The page nearest a document point, and that point on it.
    pub fn page_point(&self, document: Point) -> Option<PagePoint> {
        let page = self.layout.nearest_page(document)?;
        let shown = document - self.layout.frame(page)?.origin().to_vec2();
        Some(PagePoint { page, point: self.layout.pages[page].to_display.inverse() * shown })
    }

    /// Where the document starts and ends, padding left out (Home and End).
    pub fn start(&self) -> Point {
        self.along(self.ends().start)
    }

    pub fn end(&self) -> Point {
        self.along(self.ends().end)
    }

    /// `origin` moved into the scroll range: along the pages, until the document's start is at
    /// the end of the bar before it, or its end at the start of the bar after it; across them,
    /// until only `DRAG_STRIP` of it is left, or with `centred`, when it fits, in the middle.
    pub fn clamped(&self, origin: Point, centred: bool) -> Point {
        let Column { size, insets, .. } = self.column();
        let (area, width) = (size.width - insets.left - insets.right, self.layout.size.width);
        let strip = DRAG_STRIP.min(width * self.zoom).min(area);
        let mut point = self.layout.turned(origin);
        point.x = if centred && width * self.zoom <= area + 0.5 {
            self.x_across(0.0)
        } else {
            let last = width - (insets.left + strip) / self.zoom;
            point.x.min(last).max(-(size.width - insets.right - strip) / self.zoom)
        };
        let start = -insets.top / self.zoom;
        let end = self.layout.size.height - (size.height - insets.bottom) / self.zoom;
        point.y = point.y.min(end).max(start);
        self.layout.turned(point)
    }

    /// How far the pages' middle is from the unobscured area's, as a fraction of its width.
    pub fn across(&self) -> f64 {
        let Column { origin, size, insets } = self.column();
        let area = size.width - insets.left - insets.right;
        ((self.layout.size.width / 2.0 - origin.x) * self.zoom - insets.left - area / 2.0) / area.max(1.0)
    }

    /// This place with the pages' middle `across` from the area's (see `across()`).
    pub fn origin_across(&self, across: f64) -> Point {
        let point = Point::new(self.x_across(across), self.column().origin.y);
        self.clamped(self.layout.turned(point), false)
    }

    /// Whether the pages were moved more than a quarter of their width away from the middle.
    pub fn is_off_centre(&self) -> bool {
        let centred = self.layout.turned(self.clamped(self.origin, true)).x;
        (centred - self.column().origin.x).abs() > self.layout.size.width / 4.0
    }

    /// Whether the whole width of the document (its height, in the horizontal layout) is in view.
    pub fn fits_across(&self) -> bool {
        let Column { size, insets, .. } = self.column();
        self.layout.size.width * self.zoom <= size.width - insets.left - insets.right + 0.5
    }

    // ------------------------------------------------------------ pages

    /// The page the reader is on: `jumped_to` while it is on screen, the last page once scrolled
    /// to the end, or else the one with the largest unobscured area (the earlier of two).
    pub fn current_page(&self, jumped_to: Option<usize>) -> usize {
        let shown = self.visible();
        if let Some(page) = jumped_to
            && self.layout.frame(page).is_some_and(|frame| !frame.intersect(shown).is_zero_area())
        {
            return page;
        }
        if self.is_at_end() {
            return self.layout.pages.len() - 1;
        }
        let view = self.unobscured();
        let area = |page: usize| self.layout.frame(page).map_or(0.0, |frame| frame.intersect(view).area());
        self.layout
            .pages_in(view)
            .filter(|&page| area(page) > 0.0)
            .reduce(|best, page| if area(page) > area(best) { page } else { best })
            .or_else(|| self.layout.nearest_page(view.center()))
            .unwrap_or(0)
    }

    /// The pages on screen and one either side.
    pub fn nearby_pages(&self) -> Vec<usize> {
        let shown = self.layout.pages_in(self.visible());
        if shown.is_empty() {
            return Vec::new();
        }
        (shown.start.saturating_sub(1)..(shown.end + 1).min(self.layout.pages.len())).collect()
    }

    /// The pages in `visible` (document points) and up to `MARGIN_PAGES` more within a screen
    /// either way, the nearest first; `backing` is the screen's pixels per point.
    pub fn placed_pages(&self, visible: Rect, backing: f64) -> Vec<PlacedPage> {
        let shown = self.layout.pages_in(visible);
        let view = self.layout.turned_rect(visible);
        let near = self.layout.pages_in(self.layout.turned_rect(view.inflate(0.0, view.height())));
        let limit = shown.len() + MARGIN_PAGES;
        let mut pages = if shown.is_empty() { near.start..near.start } else { shown };
        while pages.len() < limit && (pages.end < near.end || pages.start > near.start) {
            if pages.end < near.end {
                pages.end += 1;
            }
            if pages.start > near.start && pages.len() < limit {
                pages.start -= 1;
            }
        }
        let scale = self.zoom * backing;
        pages
            .filter_map(|page| {
                let frame = self.layout.frame(page)?;
                let corner = ((frame.origin() - self.origin) * scale).to_point();
                Some(PlacedPage { page, frame, tile_offset: ((corner.round() - corner) / scale).to_point() })
            })
            .collect()
    }

    /// A page rectangle in user space, as a document rectangle.
    pub fn document_rect(&self, user: Rect, page: usize) -> Option<Rect> {
        let frame = self.layout.frame(page)?;
        Some(self.layout.pages[page].to_display.transform_rect_bbox(user) + frame.origin().to_vec2())
    }

    // ------------------------------------------------------------ jumps

    /// Where to scroll to show a destination: its point on the reading line, as far as the
    /// scroll range allows, but never before the document's start. Without a coordinate, the
    /// page's top left as shown, whichever way it is turned. Across the pages the position stays
    /// (or is the destination's `across`), unless both the page and the point are off to the
    /// side. None when there is nothing to scroll.
    pub fn origin_for(&self, destination: Destination, centred: bool) -> Option<Point> {
        let (page, frame) = (self.layout.pages.get(destination.page)?, self.layout.frame(destination.page)?);
        let shown = if destination.left.is_none() && destination.top.is_none() {
            Point::ZERO
        } else {
            let corner = page.to_display.inverse() * Point::ZERO;
            page.to_display * Point::new(destination.left.unwrap_or(corner.x), destination.top.unwrap_or(corner.y))
        };
        let target = self.layout.turned(frame.origin() + shown.to_vec2());
        if !target.is_finite() || !self.is_usable() {
            return None;
        }
        let Column { mut origin, insets, .. } = self.column();
        origin.y = (target.y - (insets.top + READING_MARGIN) / self.zoom).max(self.ends().start);
        let (frame, view) = (self.layout.turned_rect(frame), self.layout.turned_rect(self.unobscured()));
        if let Some(across) = destination.across {
            origin.x = self.x_across(across);
        } else if (frame.x1 <= view.x0 || frame.x0 >= view.x1) && !(view.x0..=view.x1).contains(&target.x) {
            origin.x = frame.x0 - insets.left / self.zoom;
        }
        Some(self.clamped(self.layout.turned(origin), centred))
    }

    /// The spot on the reading line, which `origin_for` takes back to this origin.
    pub fn reading_destination(&self) -> Option<Destination> {
        let x = self.layout.turned_rect(self.unobscured()).x0 + 1.0 / self.zoom;
        let PagePoint { page, point } = self.page_point(self.layout.turned(Point::new(x, self.reading_line())))?;
        point.is_finite().then_some(Destination { page, left: Some(point.x), top: Some(point.y), across: None })
    }

    /// Where to scroll to bring text on a page into view; None when it already is. It reads well
    /// between the bar and `bottom` (screen points): outside that band it goes 40 % of the way
    /// down it, and to the middle across if it isn't fully in view. In the horizontal layout the
    /// two trade places.
    pub fn origin_revealing(&self, page: usize, quads: Vec<Quad>, bottom: f64) -> Option<Point> {
        let shown = quads.iter().filter_map(|quad| self.document_rect(quad.bounds(), page)).reduce(|a, b| a.union(b))?;
        if !shown.is_finite() || !self.is_usable() {
            return None;
        }
        let top = self.insets.top + READING_MARGIN;
        let band = (top, bottom.max(top));
        let sides = (self.insets.left, (self.size.width - self.insets.right).max(self.insets.left));
        let (along, across) = if self.layout.horizontal { (sides, band) } else { (band, sides) };
        let within = |low: f64, high: f64, range: (f64, f64)| low >= range.0 && high <= range.1;
        let view = self.layout.turned_rect((shown - self.origin.to_vec2()).scale_from_origin(self.zoom));
        let fits_across = within(view.x0, view.x1, across);
        if fits_across && within(view.y0, view.y1, along) {
            return None;
        }
        let mut origin = self.column().origin;
        origin.y += (view.center().y - (along.0 + (along.1 - along.0) * 0.4)) / self.zoom;
        if !fits_across {
            origin.x += (view.center().x - (across.0 + across.1) / 2.0) / self.zoom;
        }
        let origin = self.clamped(self.layout.turned(origin), false);
        (origin != self.clamped(self.origin, false)).then_some(origin)
    }

    /// A screenful forward or back, less `overlap` screen points (None: a fifth of it).
    pub fn origin_stepping(&self, forward: bool, overlap: Option<f64>) -> Point {
        let length = self.layout.turned_rect(self.unobscured()).height();
        let step = overlap.map_or(length * (1.0 - STEP_OVERLAP), |overlap| (length - overlap / self.zoom).max(length / 2.0));
        self.along(self.column().origin.y + if forward { step } else { -step })
    }

    // ------------------------------------------------------------ zoom

    /// The zoom at which the document fits the unobscured area (see `Layout::fit`).
    pub fn fit(&self) -> Option<f64> {
        self.layout.fit(self.content_area())
    }

    pub fn zoom_limits(&self) -> Option<ZoomLimits> {
        self.fit().map(|fit| ZoomLimits { lowest: fit * ZOOM_RANGE.start, highest: fit * ZOOM_RANGE.end })
    }

    /// The view point to hold still while zooming to `zoom` from around `view`: across the pages,
    /// one that ends with them in the middle while they fit, or else with `view`'s spot in the
    /// middle, as far as the pages' edges allow.
    pub fn zoom_point(&self, zoom: f64, view: Point) -> Point {
        let step = 1.0 / self.zoom - 1.0 / zoom;
        let Column { origin, size, insets } = self.column();
        let (area, width) = (size.width - insets.left - insets.right, self.layout.size.width);
        let spot = self.layout.turned(self.document_point(view)).x;
        let half = area / 2.0 / zoom;
        let middle = if width * zoom <= area + 0.5 { width / 2.0 } else { spot.clamp(half, width - half) };
        let mut point = self.layout.turned(view);
        if step != 0.0 {
            point.x = (middle - (insets.left + area / 2.0) / zoom - origin.x) / step;
        }
        self.layout.turned(point)
    }

    /// `zoom` within the limits, and the fit itself when it is within 1 % of it.
    pub fn settled_zoom(&self, zoom: f64) -> Option<f64> {
        let (fit, limits) = (self.fit()?, self.zoom_limits()?);
        let zoom = (zoom.is_finite() && zoom > 0.0).then(|| zoom.clamp(limits.lowest, limits.highest))?;
        Some(if (zoom - fit).abs() <= fit * FIT_TOLERANCE { fit } else { zoom })
    }
}

impl Viewport {
    fn column(&self) -> Column {
        let Insets { top, left, bottom, right } = self.insets;
        Column {
            origin: self.layout.turned(self.origin),
            size: self.layout.turned_size(self.size),
            insets: if self.layout.horizontal { Insets { top: left, left: top, bottom: right, right: bottom } } else { self.insets },
        }
    }

    /// The column y of the reading line.
    pub fn reading_line(&self) -> f64 {
        let Column { origin, insets, .. } = self.column();
        origin.y + (insets.top + READING_MARGIN) / self.zoom
    }

    /// The column y this view starts at.
    pub fn position(&self) -> f64 {
        self.column().origin.y
    }

    /// `position()` once scrolled to `origin`.
    pub fn position_at(&self, origin: Point) -> f64 {
        self.layout.turned(origin).y
    }

    /// The column y of the origin at the document's start and end, padding left out.
    fn ends(&self) -> Range<f64> {
        let Column { size, insets, .. } = self.column();
        let start = self.layout.span.start - insets.top / self.zoom;
        start..(self.layout.span.end - (size.height - insets.bottom) / self.zoom).max(start)
    }

    /// Whether the document is scrolled to its end or past it (one that fits is at its start).
    pub fn is_at_end(&self) -> bool {
        let ends = self.ends();
        ends.end > ends.start && self.position() >= ends.end - 0.5 / self.zoom
    }

    /// This place, scrolled along the pages to a column y.
    fn along(&self, y: f64) -> Point {
        self.clamped(self.layout.turned(Point::new(self.column().origin.x, y)), false)
    }

    /// The column x of the origin with the pages' middle `across` from the area's.
    fn x_across(&self, across: f64) -> f64 {
        let Column { size, insets, .. } = self.column();
        let area = size.width - insets.left - insets.right;
        self.layout.size.width / 2.0 - (insets.left + area / 2.0 + across * area) / self.zoom
    }
}
