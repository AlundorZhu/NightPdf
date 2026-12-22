//! The Swift-facing API, exported with UniFFI (the generated module is `NightPdfCore`).
//!
//! Every export that touches page content returns `Result<_, CoreError>` and catches panics
//! itself; the others read precomputed data, or catch panics and return an empty value, so a
//! malformed PDF can never reach UniFFI's own panic handling (a crash for non-throwing calls).
//! Page content is interpreted on the pool (pool.rs), where each thread keeps its own worker
//! per document; `Document` itself is an ordinary `Send + Sync` object.

use std::collections::HashMap;
use std::fmt;
use std::num::NonZeroUsize;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use hayro::hayro_syntax::PdfData;
use lru::LruCache;
use parking_lot::Mutex;

use crate::bytes::Borrowed;
pub use crate::bytes::ByteSource;
pub use crate::geometry::{Affine, PageBox, Point, Quad, Rect, Size, TextRange};
use crate::types::{ITEM_INVISIBLE, ITEM_NEWLINE, QuadF, RENDER_EMBOLDEN, RENDER_NIGHT, TextItem, TileRequest};
pub use crate::viewport::{Insets, Layout, PagePoint, PlacedPage, Viewport, ZoomLimits};
use crate::log;
pub use crate::log::LogSink;
use crate::nav::Nav;
pub use crate::pool::CancelToken;
use crate::pool::{self, POOL};
pub use crate::results::{Growth, ResultsListing, ResultsPage, ResultsWindow};
use crate::worker::{Worker, panic_message};
use crate::{doc, render, search, selection, text};

#[derive(Clone, Debug, PartialEq, uniffi::Error)]
pub enum CoreError {
    /// Not a PDF, damaged beyond repair, password protected, or an encryption hayro can't read.
    Invalid,
    /// A PDF without pages.
    NoPages,
    /// A page index past the last page.
    PageRange,
    /// The call's `CancelToken` was cancelled before its result arrived.
    Cancelled,
    /// A caught panic, or a tile past the limits.
    Failed { message: String },
}

impl fmt::Display for CoreError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Failed { message } => write!(f, "failed: {message}"),
            other => write!(f, "{other:?}"),
        }
    }
}

impl std::error::Error for CoreError {}

/// A spot in the document: the page and, where the PDF says, a point on it in user space. A
/// missing coordinate is the page's top left corner as shown.
#[derive(Clone, Copy, Debug, Default, PartialEq, uniffi::Record)]
pub struct Destination {
    pub page: usize,
    #[uniffi(default = None)]
    pub left: Option<f64>,
    #[uniffi(default = None)]
    pub top: Option<f64>,
    /// For a way back: how far the pages' middle was from the view's (`Viewport::across`). None:
    /// the pages stay where they are across.
    #[uniffi(default = None)]
    pub across: Option<f64>,
}

#[derive(Clone, Copy, Debug, PartialEq, uniffi::Enum)]
pub enum NamedAction {
    Next,
    Previous,
    First,
    Last,
}

#[derive(Clone, Debug, PartialEq, uniffi::Enum)]
pub enum Action {
    GoTo { destination: Destination },
    /// The URI as written (see `Document::resolved`).
    Uri { uri: String },
    Named { action: NamedAction },
    /// Another file, a program, JavaScript, a destination that doesn't resolve, or no action.
    Unsupported,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct Link {
    pub rect: Rect,
    /// The areas that react when the annotation has `/QuadPoints`; empty when the whole
    /// rectangle does.
    pub quads: Vec<Quad>,
    pub action: Action,
}

/// How far around a link, in page points, a tap or click still hits it.
const LINK_SLOP: f64 = 4.0;

#[uniffi::export]
impl Link {
    pub fn contains(&self, point: Point) -> bool {
        let near = |rect: Rect| rect.inflate(LINK_SLOP, LINK_SLOP).contains(point);
        near(self.rect) && (self.quads.is_empty() || self.quads.iter().any(|quad| near(quad.bounds())))
    }
}

/// An entry of the document's contents. Ids count up from 1 in reading order.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct OutlineEntry {
    pub id: usize,
    pub title: String,
    pub destination: Option<Destination>,
    /// The entries it is under, outermost first.
    pub parents: Vec<usize>,
    pub has_children: bool,
}

/// A piece of a page, in device pixels of the page laid out at `scale` pixels per display
/// point; the origin is its top left corner and may be fractional.
#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct Tile {
    pub page: usize,
    pub scale: f64,
    pub origin: Point,
    pub width: usize,
    pub height: usize,
    /// Dark pages: the night transform over the whole tile.
    pub night: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, uniffi::Record)]
#[uniffi::export(Ord)]
pub struct TextPosition {
    pub page: usize,
    pub offset: usize,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Record)]
pub struct TextSpan {
    pub start: TextPosition,
    pub end: TextPosition,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum TextUnit {
    Character,
    Word,
    Line,
}

/// A match. Its `id` is its place in the search's walk through the document, which starts at the
/// reader's page: 0 is the first match there or after it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Record)]
pub struct SearchMatch {
    pub id: usize,
    pub page: usize,
    pub range: TextRange,
}

/// The matches found so far. `capped`: the search stopped at its limit; there are more matches.
/// `done`: no more updates come.
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Record)]
pub struct SearchUpdate {
    pub count: usize,
    pub capped: bool,
    pub done: bool,
}

/// A match with some text on either side, whitespace collapsed.
#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct Snippet {
    pub head: String,
    pub matched: String,
    pub tail: String,
}

/// Where the core's messages go. Installed once, before the first document.
#[uniffi::export]
pub fn set_log_sink(sink: Arc<dyn LogSink>) {
    log::set_sink(sink);
}

/// The threads that run hayro: one per core.
#[uniffi::export]
pub fn worker_count() -> usize {
    POOL.current_num_threads()
}

/// Lets every pool thread drop the caches and render buffers of all its workers, without
/// re-parsing (for tests that settle memory with documents open; the app trims per document).
#[uniffi::export]
pub fn trim_all_workers() {
    pool::change_workers(|workers| workers.values_mut().for_each(Worker::trim));
}

/// An open PDF.
#[derive(uniffi::Object)]
pub struct Document {
    /// The pool's key for this document's workers; never reused.
    pub(crate) id: u64,
    pub(crate) inner: Arc<doc::Document>,
    pub(crate) search_texts: search::Texts,
    pub(crate) texts: Mutex<LruCache<usize, Arc<PageText>>>,
    pub(crate) links: Mutex<LruCache<usize, Vec<Link>>>,
    outline: Vec<OutlineEntry>,
}

/// The pages whose text and links a document keeps: those used last.
pub const TEXT_PAGES: NonZeroUsize = NonZeroUsize::new(24).unwrap();
pub const LINK_PAGES: NonZeroUsize = NonZeroUsize::new(64).unwrap();

static NEXT_ID: AtomicU64 = AtomicU64::new(1);

#[uniffi::export]
impl Document {
    /// Borrows the source's bytes, without a copy, until the document and every worker built
    /// from it are gone.
    #[uniffi::constructor]
    pub fn open(source: Arc<dyn ByteSource>) -> Result<Arc<Self>, CoreError> {
        guarded(|| {
            let bytes = Borrowed::new(source).ok_or(CoreError::Invalid)?;
            let inner = doc::Document::open(PdfData::from(Arc::new(bytes)))?;
            let outline = query(Vec::new(), || Nav::new(&inner, &inner.pdf()).outline());
            Ok(Arc::new(Self {
                id: NEXT_ID.fetch_add(1, Ordering::Relaxed),
                inner: Arc::new(inner),
                search_texts: search::Texts::default(),
                texts: Mutex::new(LruCache::new(TEXT_PAGES)),
                links: Mutex::new(LruCache::new(LINK_PAGES)),
                outline,
            }))
        })
    }

    pub fn page_count(&self) -> usize {
        self.inner.pages.len()
    }

    pub fn pages(&self) -> Vec<PageBox> {
        self.inner.pages.clone()
    }

    pub fn layout(&self, horizontal: bool) -> Arc<Layout> {
        Arc::new(Layout::new(self.pages(), horizontal))
    }

    // ------------------------------------------------------------ links and contents

    /// The page's link annotations.
    pub fn links(&self, page: usize) -> Vec<Link> {
        if let Some(links) = self.links.lock().get(&page) {
            return links.to_vec();
        }
        let links = query(Vec::new(), || Nav::new(&self.inner, &self.inner.pdf()).links(page));
        self.links.lock().put(page, links.clone());
        links
    }

    pub fn link_at(&self, spot: PagePoint) -> Option<Link> {
        self.links(spot.page).into_iter().find(|link| link.contains(spot.point))
    }

    /// What following `action` does while the reader is on page `current`: jumps to a page of the
    /// document, or opens a web, mail or phone address. Never `file:` or an app's scheme: a
    /// document must not open local files or launch programs.
    pub fn resolved(&self, action: Action, current: usize) -> Action {
        let page = match &action {
            Action::Uri { uri } => {
                let uri = uri.trim();
                let scheme = uri.split_once(':').map_or(String::new(), |(scheme, _)| scheme.to_ascii_lowercase());
                return match scheme.as_str() {
                    "http" | "https" | "mailto" | "tel" => Action::Uri { uri: uri.into() },
                    _ => Action::Unsupported,
                };
            }
            Action::Named { action: NamedAction::Next } => current + 1,
            Action::Named { action: NamedAction::Previous } => current.wrapping_sub(1),
            Action::Named { action: NamedAction::First } => 0,
            Action::Named { action: NamedAction::Last } => self.page_count() - 1,
            Action::GoTo { .. } | Action::Unsupported => return action,
        };
        if page < self.page_count() {
            Action::GoTo { destination: Destination { page, ..Default::default() } }
        } else {
            Action::Unsupported
        }
    }

    /// What VoiceOver calls a link: the text under it, once the page's text is loaded, or else
    /// where it goes.
    pub fn link_label(&self, link: Link, page: usize) -> String {
        let text = self.text_if_loaded(page).and_then(|text| {
            let range = text.range_under(link.rect, link.quads)?;
            let text = String::from_utf16_lossy(&text.inner.utf16[range.start..range.end]);
            Some(search::collapsed(&text)).filter(|text| !text.is_empty())
        });
        text.unwrap_or_else(|| match link.action {
            Action::GoTo { destination } => format!("Page {}", destination.page + 1),
            Action::Uri { uri } => match uri.split_once("://") {
                Some((_, address)) => address.split(['/', '?', '#']).next().unwrap_or_default().into(),
                None => uri,
            },
            Action::Named { action } => format!("{action:?} Page"),
            Action::Unsupported => "Link".into(),
        })
    }

    /// The contents in reading order, each entry before those under it (at most 64 levels deep,
    /// 100,000 entries).
    pub fn outline(&self) -> Vec<OutlineEntry> {
        self.outline.clone()
    }

    /// The section the reader is in: the last entry that starts at or before the reading line (or
    /// page `current`, before there is a view).
    pub fn current_entry(&self, viewport: Option<Viewport>, current: usize) -> Option<OutlineEntry> {
        let reached = |destination: Destination| {
            let origin = viewport.as_ref().and_then(|v| Some((v, v.origin_for(destination, false)?)));
            origin.map_or(destination.page <= current, |(v, origin)| v.position_at(origin) <= v.position() + 1.0)
        };
        let started = self.outline.iter().take_while(|entry| entry.destination.is_none_or(reached));
        started.filter(|entry| entry.destination.is_some()).last().cloned()
    }

    // ------------------------------------------------------------ text

    /// The page's text, extracted on the pool.
    pub async fn text(self: Arc<Self>, page: usize, cancel: Arc<CancelToken>) -> Result<Arc<PageText>, CoreError> {
        cancel.guard(self.load_text(page)).await
    }

    pub fn text_if_loaded(&self, page: usize) -> Option<Arc<PageText>> {
        query(None, || self.kept_text(page))
    }

    /// The caret, word or line at a point: under it, or with `nearest` the closest. With `load`,
    /// waits for the page's text; without, None until it is loaded.
    pub fn span_at(&self, spot: PagePoint, unit: TextUnit, nearest: bool, load: bool) -> Option<TextSpan> {
        query(None, || selection::span_at(self, spot, unit, nearest, load))
    }

    pub fn span_text(&self, span: TextSpan, load: bool) -> String {
        query(String::new(), || selection::text(self, span, load))
    }

    pub fn span_is_loaded(&self, span: TextSpan) -> bool {
        query(false, || selection::is_loaded(self, span))
    }

    pub async fn span_text_loading(
        self: Arc<Self>,
        span: TextSpan,
        cancel: Arc<CancelToken>,
    ) -> Result<String, CoreError> {
        cancel.guard(selection::text_loading(&self, span)).await
    }

    /// The quads of the span on each of `pages` whose text is loaded.
    pub fn span_quads(&self, span: TextSpan, pages: Vec<usize>) -> HashMap<usize, Vec<Quad>> {
        query(HashMap::new(), || selection::quads(self, span, &pages))
    }

    pub fn range_on_page(&self, span: TextSpan, page: usize) -> Option<TextRange> {
        query(None, || selection::range_on_page(self, span, page))
    }

    pub fn move_position(&self, position: TextPosition, by: isize) -> Option<TextPosition> {
        query(None, || selection::moved(self, position, by))
    }

    pub fn offset_between(&self, from: TextPosition, to: TextPosition) -> isize {
        query(0, || selection::offset_between(self, from, to))
    }

    pub fn end_of_page(&self, page: usize) -> TextPosition {
        query(TextPosition { page, offset: selection::END }, || selection::end_of_page(self, page))
    }

    pub fn caret(&self, position: TextPosition) -> Option<Quad> {
        query(None, || selection::caret(self, position))
    }

    /// Searches the pages for `query` (whitespace collapsed) from `start` on, round to the page
    /// before it; wait for the matches with `Search::next_update`.
    pub fn search(self: Arc<Self>, query: String, start: usize) -> Result<Arc<Search>, CoreError> {
        guarded(|| Ok(Arc::new(Search(search::Run::start(self, &query, start, search::MAX_RESULTS)))))
    }

    /// The match at `range` of the page with some text on either side, for a results list, from
    /// the page's text as searched (read again if search let go of it).
    pub async fn snippet(
        self: Arc<Self>,
        page: usize,
        range: TextRange,
        cancel: Arc<CancelToken>,
    ) -> Result<Snippet, CoreError> {
        self.check(page)?;
        if let Some(text) = self.search_texts.get(page) {
            return guarded(|| Ok(search::snippet(&text, range)));
        }
        let read = pool::run(move || {
            let text = pool::with_worker(&self, |worker| worker.text(page))?.ok_or(CoreError::PageRange)?;
            Ok(search::snippet(&search::searchable(&text.utf16), range))
        });
        cancel.guard(read).await
    }

    /// Lets go of the page texts searches keep.
    pub fn drop_search_texts(&self) {
        self.search_texts.clear();
    }

    /// Renders the tile into a bitmap of premultiplied BGRA rows, `bytes_per_row` apart, whose
    /// first byte is at `address`; blocks until it is done. On an error the bitmap is untouched.
    pub fn render_tile(&self, tile: Tile, address: u64, bytes_per_row: usize) -> Result<(), CoreError> {
        let night = if tile.night { RENDER_NIGHT } else { 0 };
        let embolden = if cfg!(target_os = "macos") { RENDER_EMBOLDEN } else { 0 };
        let request = TileRequest {
            page: tile.page,
            flags: night | embolden,
            scale: tile.scale,
            origin_x: tile.origin.x,
            origin_y: tile.origin.y,
            width: tile.width.min(u32::MAX as usize) as u32,
            height: tile.height.min(u32::MAX as usize) as u32,
        };
        let result = match render::checked_len(&request) {
            Some(len) if address != 0 && bytes_per_row >= tile.width * 4 => POOL.install(|| {
                pool::with_pixels(len, |pixels| {
                    pool::with_worker(self, |worker| render::render(worker, &request, pixels)).flatten()?;
                    // SAFETY: the caller's bitmap holds the tile's rows, and nothing else writes
                    // to that part of it until this returns.
                    unsafe { render::copy_bgra(pixels, tile.width, address as *mut u8, bytes_per_row) };
                    Ok(())
                })
            }),
            _ => Err(CoreError::Failed { message: format!("a bad tile: {tile:?}") }),
        };
        if let Err(error) = &result {
            log::log(1, &format!("render page {} failed: {error}", tile.page));
        }
        result
    }

    /// Gives back memory: re-parses (dropping the decoded page content the old parse holds),
    /// then lets every pool thread drop this document's caches and render buffers, and lets go
    /// of the page texts and links kept, searches' too.
    pub fn trim(&self) {
        query((), || self.inner.trim());
        let id = self.id;
        pool::change_workers(move |workers| {
            if let Some(worker) = workers.get_mut(&id) {
                worker.trim();
            }
        });
        self.search_texts.clear();
        self.texts.lock().clear();
        self.links.lock().clear();
    }
}

impl Document {
    /// The page's text, blocking until it is extracted (for a selection that needs the page now).
    pub fn text_blocking(&self, page: usize) -> Result<Arc<PageText>, CoreError> {
        self.check(page)?;
        match self.kept_text(page) {
            Some(text) => Ok(text),
            None => POOL.install(|| self.extract_text(page)),
        }
    }

    fn check(&self, page: usize) -> Result<(), CoreError> {
        if page < self.page_count() { Ok(()) } else { Err(CoreError::PageRange) }
    }

    pub(crate) fn kept_text(&self, page: usize) -> Option<Arc<PageText>> {
        self.texts.lock().get(&page).cloned()
    }

    /// The page's text, extracted on the pool unless it is kept.
    pub(crate) async fn load_text(self: &Arc<Self>, page: usize) -> Result<Arc<PageText>, CoreError> {
        self.check(page)?;
        if let Some(text) = self.kept_text(page) {
            return Ok(text);
        }
        let document = self.clone();
        pool::run(move || document.extract_text(page)).await
    }

    /// Reads the page's text, on a pool thread, and keeps it.
    fn extract_text(&self, page: usize) -> Result<Arc<PageText>, CoreError> {
        let inner = pool::with_worker(self, |worker| worker.text(page))?.ok_or(CoreError::PageRange)?;
        let text = Arc::new(PageText { inner });
        self.texts.lock().put(page, text.clone());
        Ok(text)
    }
}

impl Drop for Document {
    fn drop(&mut self) {
        let id = self.id;
        pool::change_workers(move |workers| drop(workers.remove(&id)));
    }
}

/// The query as searched: trimmed, and with each run of whitespace one space.
#[uniffi::export]
pub fn normalized_query(query: &str) -> String {
    search::collapsed(query)
}

/// A search (`Document::search`) and the matches it found; dropping it stops it.
#[derive(uniffi::Object)]
pub struct Search(pub(crate) Arc<search::Run>);

#[uniffi::export]
impl Search {
    /// Waits for more matches (about ten times a second) or the end of the search; `Cancelled` after
    /// the last update, or once `cancel()` was called.
    pub async fn next_update(&self) -> Result<SearchUpdate, CoreError> {
        self.0.next_update().await
    }

    /// The match `index` steps into the search.
    pub fn match_at(&self, index: usize) -> Option<SearchMatch> {
        query(None, || self.0.match_at(index))
    }

    /// The page's matches, in the order they are on the page.
    pub fn ranges(&self, page: usize) -> Vec<TextRange> {
        query(Vec::new(), || self.0.ranges(page))
    }

    /// What the results list shows (results.rs): the pages of `window`, or with None those around
    /// match `current`; with `growth`, more of them. None without a match.
    pub fn listing(
        &self,
        window: Option<ResultsWindow>,
        current: usize,
        growth: Option<Growth>,
    ) -> Option<ResultsListing> {
        query(None, || self.0.listing(window, current, growth))
    }

    pub fn cancel(&self) {
        query((), || self.0.cancel());
    }
}

impl Drop for Search {
    fn drop(&mut self) {
        query((), || self.0.cancel());
    }
}

/// One page's text: the string and where each character sits, queried in place. Offsets and
/// ranges are UTF-16 units, as in `NSString`; points and quads are in user space. The queries
/// never fail: they clamp their inputs and answer with an empty value on a panic.
#[derive(uniffi::Object)]
pub struct PageText {
    pub(crate) inner: text::TextPage,
}

#[uniffi::export]
impl PageText {
    /// The text, one UTF-16 unit per unit of the offsets (an unpaired surrogate reads U+FFFD).
    pub fn string(&self) -> String {
        query(String::new(), || String::from_utf16_lossy(&self.inner.utf16))
    }

    /// The caret offset for a point: before or after the character under it, whichever half
    /// the point is in. With `nearest`, the closest character when none is under the point;
    /// None for a page without text or a point that is not a number.
    pub fn hit(&self, point: Point, nearest: bool) -> Option<usize> {
        if !point.is_finite() {
            return None;
        }
        let (x, y) = (point.x.clamp(-FAR, FAR) as f32, point.y.clamp(-FAR, FAR) as f32);
        query(None, || self.inner.hit(x, y, nearest)).map(|offset| offset as usize)
    }

    /// The word at an offset; a space or punctuation mark is a word of its own.
    pub fn word(&self, offset: usize) -> TextRange {
        self.unit_at(offset, text::TextPage::word)
    }

    /// The line at an offset, without its line break.
    pub fn line(&self, offset: usize) -> TextRange {
        self.unit_at(offset, text::TextPage::line_range)
    }

    /// One quad per line the range touches; rotated for rotated text.
    pub fn quads(&self, range: TextRange) -> Vec<Quad> {
        let (start, end) = (self.clamp(range.start), self.clamp(range.end));
        query(Vec::new(), || self.inner.rects(start, end).into_iter().map(quad).collect())
    }

    /// The text under a link: from the first to the last visible character, line breaks aside,
    /// whose box's centre is in `rect` (bottom and left edges included, top and right not) and,
    /// when `quads` isn't empty, in one of them. None when no character is.
    pub fn range_under(&self, rect: Rect, quads: Vec<Quad>) -> Option<TextRange> {
        query(None, || {
            let rect = rect.abs();
            let on_link = |item: &&TextItem| {
                let centre = quad(item.quad).bounds().center();
                item.flags as u32 & (ITEM_NEWLINE | ITEM_INVISIBLE) == 0
                    && rect.contains(centre)
                    && (quads.is_empty() || quads.iter().any(|quad| quad.contains(centre)))
            };
            let range = |item: &TextItem| {
                let start = item.utf16_start as usize;
                TextRange { start, end: start + item.utf16_len as usize }
            };
            self.inner.items.iter().filter(on_link).map(range).reduce(|found, range| TextRange {
                start: found.start.min(range.start),
                end: found.end.max(range.end),
            })
        })
    }
}

impl PageText {
    fn clamp(&self, offset: usize) -> u32 {
        offset.min(self.inner.utf16.len()) as u32
    }

    fn unit_at(&self, offset: usize, unit: fn(&text::TextPage, u32) -> (u32, u32)) -> TextRange {
        let offset = self.clamp(offset);
        let (start, end) = query((offset, offset), || unit(&self.inner, offset));
        TextRange { start: start as usize, end: end as usize }
    }
}

/// Points further out than this are as good as infinitely far, and still finite as `f32`.
const FAR: f64 = 1e7;

/// Runs a throwing export's body; a panic comes back as `Failed`.
pub(crate) fn guarded<T>(body: impl FnOnce() -> Result<T, CoreError>) -> Result<T, CoreError> {
    catch_unwind(AssertUnwindSafe(body))
        .unwrap_or_else(|panic| Err(CoreError::Failed { message: panic_message(panic.as_ref()) }))
}

/// Runs a non-throwing export's body; a panic gives `empty` (the panic hook has logged it).
pub(crate) fn query<T>(empty: T, body: impl FnOnce() -> T) -> T {
    catch_unwind(AssertUnwindSafe(body)).unwrap_or(empty)
}

pub(crate) fn quad(q: QuadF) -> Quad {
    let point = |x: f32, y: f32| Point::new(x as f64, y as f64);
    Quad { p0: point(q.x0, q.y0), p1: point(q.x1, q.y1), p2: point(q.x2, q.y2), p3: point(q.x3, q.y3) }
}
