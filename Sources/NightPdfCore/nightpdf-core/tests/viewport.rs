//! Page placement and the scroll geometry both platforms share (src/viewport.rs).

mod support;

use std::sync::{Arc, LazyLock};

use nightpdf_core::api::{Affine, Destination, Document, Insets, Layout, PageBox, Point, Quad, Rect, Size, Viewport};
use support::pdf::{PageSpec, simple};

const LETTER: Size = Size::new(612.0, 792.0);
const LANDSCAPE: Size = Size::new(792.0, 612.0);
const PHONE: Size = Size::new(393.0, 852.0);

fn layout(sizes: &[Size], horizontal: bool) -> Layout {
    let page = |&size| PageBox { crop: Rect::from_origin_size((0.0, 0.0), size), rotation: 0, size, to_display: Affine::IDENTITY };
    Layout::new(sizes.iter().map(page).collect(), horizontal)
}

/// Twelve pages: every rotation, letter-sized or with a small offset crop box.
static PAGES: LazyLock<Arc<Document>> = LazyLock::new(|| {
    let page = |i: usize| {
        let crop = if i % 3 == 1 { "/CropBox [50 100 400 600]" } else { "" };
        PageSpec::new(&format!("/MediaBox [0 0 612 792] {crop} /Rotate {}", [0, 90, 180, 270][i % 4]), "")
    };
    support::open(simple(&(0..12).map(page).collect::<Vec<_>>())).unwrap().0
});

fn view(horizontal: bool, zoom: f64, top: f64, bottom: f64) -> Viewport {
    let insets = Insets { top, bottom, ..Default::default() };
    let view = Viewport { layout: PAGES.layout(horizontal), zoom, origin: Point::ZERO, size: PHONE, insets };
    Viewport { origin: view.start(), ..view }
}

fn on(page: usize) -> Destination {
    Destination { page, ..Default::default() }
}

fn jump(view: &Viewport, destination: Destination) -> Viewport {
    Viewport { origin: view.origin_for(destination, false).unwrap(), ..view.clone() }
}

fn assert_near(got: f64, want: f64) {
    assert!((got - want).abs() < 1e-6, "{got}, expected {want}");
}

#[test]
fn a_column_has_even_gaps_centred_pages_and_padding() {
    let column = layout(&[LETTER, LANDSCAPE, LETTER], false);
    let frame = |x, y, size| Rect::from_origin_size((x, y), size);
    assert_eq!(column.frames(), [frame(90.0, 798.0, LETTER), frame(0.0, 1602.0, LANDSCAPE), frame(90.0, 2226.0, LETTER)]);
    assert_eq!((column.span(), column.size()), (792.0..3024.0, Size::new(792.0, 3816.0)));
    assert_eq!(column.fit(Size::new(396.0, 0.0)), Some(0.5));
}

#[test]
fn a_row_is_the_column_on_its_side_and_fits_every_page_whole() {
    let row = layout(&[LETTER, LANDSCAPE, LETTER], true);
    let frame = |x, y, size| Rect::from_origin_size((x, y), size);
    assert_eq!(row.frames(), [frame(618.0, 0.0, LETTER), frame(1242.0, 90.0, LANDSCAPE), frame(2046.0, 0.0, LETTER)]);
    assert_eq!((row.span(), row.size()), (612.0..2664.0, Size::new(3276.0, 792.0)));
    assert_eq!(row.fit(Size::new(393.0, 700.0)), Some(393.0 / 792.0));
    assert_eq!(row.fit(Size::new(2000.0, 396.0)), Some(0.5));
    assert_eq!(row.fit(Size::new(393.0, 0.0)), None);
    assert_eq!(row.nearest_page(Point::new(1234.0, 50.0)), Some(0), "nearer the first page's end");
    assert_eq!(row.pages_in(Rect::new(1600.0, -500.0, 2100.0, -490.0)), 1..3);
}

#[test]
fn pages_near_a_point_and_in_a_rectangle() {
    let column = layout(&[LETTER; 9], false);   // page 0 spans y 798…1590, page 1 from 1602
    let nearest = |y| column.nearest_page(Point::new(40.0, y));
    assert_eq!([0.0, 1592.0, 1596.0, 1598.0, 99_999.0].map(nearest), [Some(0), Some(0), Some(0), Some(1), Some(8)]);
    assert_eq!(nearest(f64::NAN), None);
    let pages = |y0, y1| column.pages_in(Rect::new(0.0, y0, 612.0, y1));
    assert_eq!((pages(792.0, 892.0), pages(1492.0, 1692.0), pages(0.0, 99_999.0)), (0..1, 0..2, 0..9));
    for (y0, y1) in [(1591.0, 1601.0), (0.0, 792.0), (8792.0, 8892.0)] {
        assert!(pages(y0, y1).is_empty(), "only a gap or padding");
    }
}

#[test]
fn nothing_to_show_gives_none_not_nan() {
    let odd = [Size::ZERO, Size::new(f64::NAN, -5.0)];
    for horizontal in [false, true] {
        let (empty, zero) = (layout(&[], horizontal), layout(&odd, horizontal));
        assert_eq!((empty.frames().len(), empty.size(), empty.nearest_page(Point::ZERO)), (0, Size::ZERO, None));
        assert_eq!((empty.fit(PHONE), zero.fit(PHONE)), (None, None));
        assert!(zero.frames().iter().all(|frame| frame.is_finite()));
    }
    let usable = view(false, 1.0, 0.0, 0.0);
    let no_pages = Viewport { layout: Arc::new(layout(&[], false)), ..usable.clone() };
    for view in [Viewport { size: Size::ZERO, ..usable.clone() }, Viewport { zoom: f64::NAN, ..usable.clone() }, no_pages] {
        assert!(!view.is_usable());
        assert_eq!((view.origin_for(on(0), false), view.origin_revealing(0, vec![], 100.0)), (None, None));
    }
    assert_eq!(usable.origin_for(on(99), false), None);
}

#[test]
fn a_reading_destination_is_the_exact_inverse_of_a_jump() {
    for horizontal in [false, true] {
        for zoom in [0.5, 0.64, 1.0, 2.5, 8.0] {
            for top in [0.0, 59.0, 120.0] {
                let start = view(horizontal, zoom, top, 40.0);
                for (page, info) in PAGES.pages().iter().enumerate() {
                    let user = info.to_display.inverse() * Point::new(40.0, 300.0);
                    for (left, top) in [(None, None), (Some(user.x), None), (None, Some(user.y)), (Some(user.x), Some(user.y))] {
                        let there = jump(&start, Destination { page, left, top, across: None });
                        let back = jump(&there, there.reading_destination().unwrap());
                        let error = (back.origin - there.origin).hypot() * zoom;
                        assert!(error < 0.5, "page {page} {left:?} {top:?} zoom {zoom}: {error}");
                    }
                }
            }
        }
    }
}

/// A destination with one coordinate keeps the other at the page's top left as shown: the one that
/// sets the shown height lands on the reading line, the other alone means the page's top.
#[test]
fn destinations_follow_the_page_as_shown() {
    let start = view(false, 1.0, 59.0, 0.0);
    for page in 4..8 {   // mid-document, where nothing is clamped; one of each rotation
        let top = start.layout.frame(page).unwrap().y0;
        let user = PAGES.pages()[page].to_display.inverse() * Point::new(50.0, 200.0);
        let (x, y) = (Destination { left: Some(user.x), ..on(page) }, Destination { top: Some(user.y), ..on(page) });
        let (height, other) = if page % 2 == 0 { (y, x) } else { (x, y) };
        assert_near(jump(&start, on(page)).reading_line(), top);
        assert_near(jump(&start, height).reading_line(), top + 200.0);
        assert_near(jump(&start, other).reading_line(), top);
    }
}

#[test]
fn the_start_the_end_and_the_scroll_range_past_them() {
    let view = view(false, 1.0, 59.0, 40.0);
    let (height, last) = (view.layout.size().height, 11);
    assert_eq!(view.start().y, 792.0 - 59.0, "the first page's margin at the bar");
    assert_eq!(jump(&view, on(0)).origin, view.start(), "a jump to the first page stops at the start");
    assert_near(view.end().y, height - 612.0 - 852.0 + 40.0);
    let last_start = jump(&view, on(last)).origin.y;
    assert_near(last_start, view.layout.frame(last).unwrap().y0 - 59.0 - 12.0);
    assert!(last_start > view.end().y);
    assert_eq!(view.clamped(Point::new(0.0, -1000.0), false).y, -59.0);
    assert_near(view.clamped(Point::new(0.0, 1e9), false).y, height - 852.0 + 40.0);
}

#[test]
fn a_strip_of_the_document_stays_in_view_and_a_narrow_one_centres() {
    for horizontal in [false, true] {
        let size = Size::new(800.0, 600.0);
        let view = Viewport { size, ..view(horizontal, 0.25, 0.0, 0.0) };
        let (width, room) = if horizontal { (view.layout.size().height, 600.0) } else { (view.layout.size().width, 800.0) };
        let across = |x: f64, centred| {
            let point = view.clamped(if horizontal { Point::new(0.0, x) } else { Point::new(x, 0.0) }, centred);
            if horizontal { point.y } else { point.x }
        };
        assert_near(across(1e9, false), width - 48.0 / 0.25);
        assert_near(across(-1e9, false), -(room - 48.0) / 0.25);
        assert_near(across(-1000.0, false), -1000.0);
        assert_near(-across(500.0, true) * 0.25, (room - width * 0.25) / 2.0);
    }
}

#[test]
fn the_shift_across_is_kept_and_told_off_centre() {
    let view = view(false, 0.4, 59.0, 0.0);
    let centred = Viewport { origin: view.clamped(view.origin, true), ..view.clone() };
    assert_near(centred.across(), 0.0);
    assert!(!centred.is_off_centre() && centred.fits_across());
    let moved = Viewport { origin: centred.origin_across(0.2), ..view.clone() };
    assert_near(moved.across(), 0.2);
    assert!(moved.is_off_centre());
    let back = jump(&centred, Destination { across: Some(0.2), ..on(5) });
    assert_near(back.across(), 0.2);
    // Zoomed in with the page in view, a jump keeps x.
    let zoomed = Viewport { zoom: 2.5, origin: Point::new(300.0, 800.0), ..view };
    assert_eq!(jump(&zoomed, on(6)).origin.x, 300.0);
}

#[test]
fn the_current_page_has_the_largest_area_or_is_the_last_at_the_end() {
    let start = view(false, 1.0, 59.0, 0.0);
    assert_eq!((start.current_page(None), jump(&start, on(3)).current_page(None)), (0, 3));
    for origin in [start.end(), start.clamped(Point::new(0.0, 1e9), false)] {
        let end = Viewport { origin, ..start.clone() };
        assert!(end.is_at_end() && end.current_page(None) == 11);
        assert_eq!(end.current_page(Some(10)), if origin == start.end() { 10 } else { 11 }, "the page jumped to, on screen");
    }
    let letters = Viewport { layout: Arc::new(layout(&[LETTER; 9], false)), insets: Insets::default(), ..start };
    let page = |y, height| Viewport { origin: Point::new(0.0, y), size: Size::new(612.0, height), ..letters.clone() }.current_page(None);
    assert_eq!(page(1492.0, 400.0), 1);
    assert_eq!(page(1490.0, 212.0), 0, "a tie goes to the earlier page");
    assert_eq!((page(1591.0, 10.0), page(100.0, 300.0)), (0, 0), "only a gap or padding: the nearest page");
    let short = Viewport { layout: Arc::new(layout(&[LETTER], false)), zoom: 0.5, ..letters.clone() };
    assert!(!short.is_at_end(), "a document that fits is at its start");
}

#[test]
fn pages_are_placed_nearest_first_with_tiles_on_whole_pixels() {
    let view = Viewport { zoom: 0.64, ..jump(&view(false, 0.64, 59.0, 0.0), on(5)) };
    let placed = view.placed_pages(view.visible(), 3.0);
    let pages: Vec<_> = placed.iter().map(|placed| placed.page).collect();
    let shown = view.layout.pages_in(view.visible());
    assert!(shown.clone().all(|page| pages.contains(&page)) && pages.len() > shown.len(), "{pages:?} around {shown:?}");
    assert_eq!(view.nearby_pages(), (shown.start - 1..shown.end + 1).collect::<Vec<_>>());
    for placed in placed {
        let corner = (placed.frame.origin() + placed.tile_offset.to_vec2() - view.origin) * (0.64 * 3.0);
        assert!((corner - corner.round()).hypot() < 1e-6, "{placed:?}");
    }
    let tiny = Viewport { zoom: 0.01, layout: Arc::new(layout(&[LETTER; 500], false)), ..view };
    let shown = tiny.layout.pages_in(tiny.visible()).len();
    assert_eq!(tiny.placed_pages(tiny.visible(), 2.0).len(), shown + 8);
}

#[test]
fn a_match_out_of_the_band_goes_into_it() {
    let start = jump(&view(false, 1.0, 59.0, 0.0), on(4));   // upright, letter-sized
    let (bottom, frame) = (852.0 * 0.45, start.layout.frame(4).unwrap());
    // A rectangle of the document as a quad of page 4.
    let quad = |x: f64, y: f64, width: f64, height: f64| {
        let corner = |x, y| PAGES.pages()[4].to_display.inverse() * (Point::new(x, y) - frame.origin().to_vec2());
        vec![Quad { p0: corner(x, y + height), p1: corner(x + width, y + height), p2: corner(x + width, y), p3: corner(x, y) }]
    };
    let Point { x, y } = start.origin;
    assert_eq!(start.origin_revealing(4, quad(x + 100.0, y + 100.0, 80.0, 14.0), bottom), None, "already in it");
    let moved = start.origin_revealing(4, quad(x + 100.0, y + 700.0, 80.0, 14.0), bottom).unwrap();
    assert_near(y + 707.0 - moved.y, 71.0 + (bottom - 71.0) * 0.4);
    assert_near(moved.x, x);
    // Off to the side, zoomed in: centred across too.
    let zoomed = Viewport { zoom: 2.5, ..start };
    let moved = zoomed.origin_revealing(4, quad(500.0, y + 60.0, 40.0, 10.0), bottom).unwrap();
    assert_near((520.0 - moved.x) * 2.5, 393.0 / 2.0);
}

#[test]
fn a_step_is_a_screenful_less_an_overlap() {
    let there = jump(&view(false, 0.64, 59.0, 80.0), on(5));
    let screen = (852.0 - 59.0 - 80.0) / 0.64;
    let step = |forward, overlap| there.origin_stepping(forward, overlap).y - there.origin.y;
    assert_near(step(true, None), 0.8 * screen);
    assert_near(step(false, None), -0.8 * screen);
    assert_near(step(true, Some(40.0)), screen - 40.0 / 0.64);
    let row = jump(&view(true, 0.64, 59.0, 80.0), on(5));
    assert_near(row.origin_stepping(true, None).x - row.origin.x, 0.8 * 393.0 / 0.64);
}

#[test]
fn a_zoom_settles_within_its_limits_or_on_the_fit() {
    let view = view(false, 1.0, 59.0, 34.0);
    let fit = 393.0 / 792.0;
    assert_eq!(view.fit(), Some(fit));
    assert_eq!([fit * 1.009, fit * 0.991, 1.0].map(|zoom| view.settled_zoom(zoom)), [Some(fit), Some(fit), Some(1.0)]);
    assert_eq!((view.settled_zoom(1e9), view.settled_zoom(1e-9)), (Some(fit * 12.0), Some(fit * 0.1)));
    assert_eq!((view.settled_zoom(f64::NAN), view.settled_zoom(0.0)), (None, None));
}

#[test]
fn the_section_being_read_is_the_last_that_starts_at_the_reading_line() {
    let doc = support::open(support::fetched("basicapi")).unwrap().0;   // INDEX, Chapter 1, 1.1 on pages 0, 1, 2
    let title = |viewport, page| doc.current_entry(viewport, page).map(|entry| entry.title);
    assert_eq!((title(None, 0).as_deref(), title(None, 1).as_deref()), (Some("INDEX"), Some("Chapter 1")));
    let base = Viewport { layout: doc.layout(false), ..view(false, 2.0, 59.0, 0.0) };
    let start = Viewport { origin: base.start(), ..base };
    assert_eq!(title(Some(start.clone()), 0).as_deref(), Some("INDEX"));
    assert_eq!(title(Some(jump(&start, on(1))), 1).as_deref(), Some("Chapter 1"));
}
