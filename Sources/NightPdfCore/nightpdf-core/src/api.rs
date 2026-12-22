//! The Swift-facing API, exported with UniFFI (the generated module is `NightPdfCore`).
//!
//! Every export that touches page content returns `Result<_, CoreError>` and catches panics
//! itself; the others read precomputed data, or catch panics and return an empty value, so a
//! malformed PDF can never reach UniFFI's own panic handling (a crash for non-throwing calls).
//! Page content is interpreted on the pool (pool.rs), where each thread keeps its own worker
//! per document; `Document` itself is an ordinary `Send + Sync` object.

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
use crate::types::{ITEM_INVISIBLE, ITEM_NEWLINE, QuadF, RENDER_EMBOLDEN, RENDER_NIGHT, TileRequest};
use crate::log;
pub use crate::log::LogSink;
use crate::nav::Nav;
pub use crate::pool::CancelToken;
use crate::pool::{self, POOL};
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

/// An axis-aligned rectangle in user space.
#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct Rect {
    pub x0: f64,
    pub y0: f64,
    pub x1: f64,
    pub y1: f64,
}

/// Four corners in user space: bottom left, bottom right, top right, top left along the text
/// or link direction (rotated text gives a rotated quad).
#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct Quad {
    pub x0: f64,
    pub y0: f64,
    pub x1: f64,
    pub y1: f64,
    pub x2: f64,
    pub y2: f64,
    pub x3: f64,
    pub y3: f64,
}

#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct Transform {
    pub a: f64,
    pub b: f64,
    pub c: f64,
    pub d: f64,
    pub tx: f64,
    pub ty: f64,
}

/// A page's crop box (intersected with its media box), `/Rotate` in degrees (0, 90, 180, 270),
/// display size in points (width and height swapped for 90 and 270), and the transform from
/// user space to display space (origin at the top left of the crop box, y down, rotation
/// applied), as hayro renders the page.
#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct PageBox {
    pub crop: Rect,
    pub rotation: u16,
    pub width: f64,
    pub height: f64,
    pub to_display: Transform,
}

/// A resolved destination: the page, and where on it when the PDF says.
#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct Destination {
    pub page: u32,
    pub left: Option<f64>,
    pub top: Option<f64>,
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
    /// The URI as written; Swift decides which schemes it opens.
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

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct OutlineItem {
    pub title: Option<String>,
    pub action: Action,
    pub children: Vec<OutlineItem>,
}

/// A piece of a page, in device pixels of the page laid out at `scale` pixels per display
/// point; the origin is its top left corner and may be fractional.
#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct Tile {
    pub page: u32,
    pub scale: f64,
    pub origin_x: f64,
    pub origin_y: f64,
    pub width: u32,
    pub height: u32,
    /// Dark pages: the night transform over the whole tile.
    pub night: bool,
}

/// A UTF-16 range, `start..end`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Record)]
pub struct TextRange {
    pub start: u32,
    pub end: u32,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, uniffi::Record)]
#[uniffi::export(Ord)]
pub struct TextPosition {
    pub page: u32,
    pub offset: u32,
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

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct PageQuads {
    pub page: u32,
    pub quads: Vec<Quad>,
}

/// One page's matches, in the order they are on the page.
#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct PageMatches {
    pub page: u32,
    pub ranges: Vec<TextRange>,
}

/// What a search found since the last update, in the order searched. `capped`: the search
/// stopped at its limit; there are more matches. `done`: no more updates come.
#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct SearchUpdate {
    pub pages: Vec<PageMatches>,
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
pub fn worker_count() -> u32 {
    POOL.current_num_threads() as u32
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
    pub(crate) texts: Mutex<LruCache<u32, Arc<PageText>>>,
    pub(crate) links: Mutex<LruCache<u32, Vec<Link>>>,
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
            Ok(Arc::new(Self {
                id: NEXT_ID.fetch_add(1, Ordering::Relaxed),
                inner: Arc::new(inner),
                search_texts: search::Texts::default(),
                texts: Mutex::new(LruCache::new(TEXT_PAGES)),
                links: Mutex::new(LruCache::new(LINK_PAGES)),
            }))
        })
    }

    pub fn page_count(&self) -> u32 {
        self.inner.page_count()
    }

    pub fn pages(&self) -> Vec<PageBox> {
        self.inner.pages.clone()
    }

    /// The page's link annotations.
    pub fn links(&self, page: u32) -> Result<Vec<Link>, CoreError> {
        self.check(page)?;
        if let Some(links) = self.links.lock().get(&page) {
            return Ok(links.to_vec());
        }
        let links = guarded(|| Ok(Nav::new(&self.inner, &self.inner.pdf()).links(page as usize)))?;
        self.links.lock().put(page, links.clone());
        Ok(links)
    }

    /// The document's contents, as a tree (at most 64 levels deep, 100,000 entries).
    pub fn outline(&self) -> Result<Vec<OutlineItem>, CoreError> {
        guarded(|| Ok(Nav::new(&self.inner, &self.inner.pdf()).outline()))
    }

    /// The page's text, extracted on the pool.
    pub async fn text(self: Arc<Self>, page: u32, cancel: Arc<CancelToken>) -> Result<Arc<PageText>, CoreError> {
        cancel.guard(self.load_text(page)).await
    }

    /// The page's text, blocking until it is extracted (for a selection that needs the page now).
    pub fn text_blocking(&self, page: u32) -> Result<Arc<PageText>, CoreError> {
        self.check(page)?;
        match self.kept_text(page) {
            Some(text) => Ok(text),
            None => POOL.install(|| self.extract_text(page)),
        }
    }

    pub fn text_if_loaded(&self, page: u32) -> Option<Arc<PageText>> {
        query(None, || self.kept_text(page))
    }

    pub fn span_at(&self, page: u32, x: f64, y: f64, unit: TextUnit, nearest: bool, load: bool) -> Option<TextSpan> {
        query(None, || selection::span_at(self, page, x, y, unit, nearest, load))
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

    pub fn span_quads(&self, span: TextSpan, first: u32, last: u32) -> Vec<PageQuads> {
        query(Vec::new(), || selection::quads(self, span, first, last))
    }

    pub fn range_on_page(&self, span: TextSpan, page: u32) -> Option<TextRange> {
        query(None, || selection::range_on_page(self, span, page))
    }

    pub fn move_position(&self, position: TextPosition, by: i64) -> Option<TextPosition> {
        query(None, || selection::moved(self, position, by))
    }

    pub fn offset_between(&self, from: TextPosition, to: TextPosition) -> i64 {
        query(0, || selection::offset_between(self, from, to))
    }

    pub fn end_of_page(&self, page: u32) -> TextPosition {
        query(TextPosition { page, offset: selection::END }, || selection::end_of_page(self, page))
    }

    pub fn caret(&self, position: TextPosition) -> Option<Quad> {
        query(None, || selection::caret(self, position))
    }

    /// Searches the pages for `query` (whitespace collapsed) from `start` on, round to the page
    /// before it; pull the matches with `Search::next_update`.
    pub fn search(self: Arc<Self>, query: String, start: u32) -> Result<Arc<Search>, CoreError> {
        guarded(|| Ok(Arc::new(Search(search::Run::start(self, &query, start, search::MAX_RESULTS)))))
    }

    /// The match at `range` of the page with some text on either side, for a results list, from
    /// the page's text as searched (read again if search let go of it).
    pub async fn snippet(
        self: Arc<Self>,
        page: u32,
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
    fn check(&self, page: u32) -> Result<(), CoreError> {
        if page < self.inner.page_count() { Ok(()) } else { Err(CoreError::PageRange) }
    }

    pub(crate) fn kept_text(&self, page: u32) -> Option<Arc<PageText>> {
        self.texts.lock().get(&page).cloned()
    }

    /// The page's text, extracted on the pool unless it is kept.
    pub(crate) async fn load_text(self: &Arc<Self>, page: u32) -> Result<Arc<PageText>, CoreError> {
        self.check(page)?;
        if let Some(text) = self.kept_text(page) {
            return Ok(text);
        }
        let document = self.clone();
        pool::run(move || document.extract_text(page)).await
    }

    /// Reads the page's text, on a pool thread, and keeps it.
    fn extract_text(&self, page: u32) -> Result<Arc<PageText>, CoreError> {
        let inner = pool::with_worker(self, |worker| worker.text(page))?.ok_or(CoreError::PageRange)?;
        let text = Arc::new(PageText { page, inner });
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

/// A search under way (`Document::search`); dropping it stops it.
#[derive(uniffi::Object)]
pub struct Search(pub(crate) Arc<search::Run>);

#[uniffi::export]
impl Search {
    /// The matches found since the last update, once there are some (about ten times a second)
    /// or the search is over; `Cancelled` after the last one, or once `cancel()` was called.
    pub async fn next_update(&self) -> Result<SearchUpdate, CoreError> {
        self.0.next_update().await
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

/// Renders the tile into `pixels` as tightly packed RGBA rows (opaque), blocking until it is
/// done. `pixels` must be exactly `width * height * 4` bytes; on an error it holds the paper colour.
///
/// A free function, not a `Document` method: UniFFI 0.33.0's Swift protocol template drops
/// `inout` from `&mut [u8]` method arguments, so the generated class would not conform to its
/// own protocol.
#[uniffi::export]
pub fn render_tile(document: Arc<Document>, tile: Tile, pixels: &mut [u8]) -> Result<(), CoreError> {
    let mut flags = 0;
    if tile.night {
        flags |= RENDER_NIGHT;
    }
    if cfg!(target_os = "macos") {
        flags |= RENDER_EMBOLDEN;
    }
    let request = TileRequest {
        page: tile.page,
        flags,
        scale: tile.scale,
        origin_x: tile.origin_x,
        origin_y: tile.origin_y,
        width: tile.width,
        height: tile.height,
    };
    let len = render::checked_len(&request).ok_or_else(|| CoreError::Failed {
        message: format!(
            "tile {}×{} at scale {} is past the limits ({} px a side, {} px, scale {})",
            tile.width,
            tile.height,
            tile.scale,
            render::MAX_SIDE,
            render::MAX_PIXELS,
            render::MAX_SCALE
        ),
    })?;
    if pixels.len() != len {
        return Err(CoreError::Failed { message: format!("tile buffer of {} bytes, {len} needed", pixels.len()) });
    }
    let render = |worker: &mut Worker| render::render(worker, &request, pixels);
    let result = POOL.install(|| pool::with_worker(&document, render)).flatten();
    if result.is_err() {
        query((), || render::fill_paper(pixels, flags));
    }
    result
}

/// One page's text: the string and where each character sits, queried in place. Offsets and
/// ranges are UTF-16 units, as in `NSString`; points and quads are in user space. The queries
/// never fail: they clamp their inputs and answer with an empty value on a panic.
#[derive(uniffi::Object)]
pub struct PageText {
    pub(crate) page: u32,
    pub(crate) inner: text::TextPage,
}

#[uniffi::export]
impl PageText {
    pub fn page(&self) -> u32 {
        self.page
    }

    /// The text, one UTF-16 unit per unit of the offsets (an unpaired surrogate reads U+FFFD).
    pub fn string(&self) -> String {
        query(String::new(), || String::from_utf16_lossy(&self.inner.utf16))
    }

    /// The caret offset for a point: before or after the character under it, whichever half
    /// the point is in. With `nearest`, the closest character when none is under the point;
    /// None for a page without text or a point that is not a number.
    pub fn hit(&self, x: f64, y: f64, nearest: bool) -> Option<u32> {
        if !x.is_finite() || !y.is_finite() {
            return None;
        }
        let (x, y) = (x.clamp(-FAR, FAR) as f32, y.clamp(-FAR, FAR) as f32);
        query(None, || self.inner.hit(x, y, nearest))
    }

    /// The word at an offset; a space or punctuation mark is a word of its own.
    pub fn word(&self, offset: u32) -> TextRange {
        let offset = self.clamp(offset);
        query(TextRange { start: offset, end: offset }, || range(self.inner.word(offset)))
    }

    /// The line at an offset, without its line break.
    pub fn line(&self, offset: u32) -> TextRange {
        let offset = self.clamp(offset);
        query(TextRange { start: offset, end: offset }, || range(self.inner.line_range(offset)))
    }

    /// One quad per line the range touches; rotated for rotated text.
    pub fn quads(&self, start: u32, end: u32) -> Vec<Quad> {
        let (start, end) = (self.clamp(start), self.clamp(end));
        query(Vec::new(), || self.inner.rects(start, end).into_iter().map(quad).collect())
    }

    /// The bounding rectangle of each of `quads(start, end)`.
    pub fn line_rects(&self, start: u32, end: u32) -> Vec<Rect> {
        let (start, end) = (self.clamp(start), self.clamp(end));
        query(Vec::new(), || self.inner.rects(start, end).into_iter().map(|q| bounds(&quad(q))).collect())
    }

    /// The text under a link: from the first to the last visible character, line breaks aside,
    /// whose box's centre is in `rect` (bottom and left edges included, top and right not) and,
    /// when `quads` isn't empty, in one of them. None when no character is.
    pub fn range_under(&self, rect: Rect, quads: Vec<Quad>) -> Option<TextRange> {
        query(None, || {
            let (x0, x1) = (rect.x0.min(rect.x1), rect.x0.max(rect.x1));
            let (y0, y1) = (rect.y0.min(rect.y1), rect.y0.max(rect.y1));
            let mut found: Option<TextRange> = None;
            for item in &self.inner.items {
                if item.flags as u32 & (ITEM_NEWLINE | ITEM_INVISIBLE) != 0 {
                    continue;
                }
                let b = bounds(&quad(item.quad));
                let (cx, cy) = ((b.x0 + b.x1) / 2.0, (b.y0 + b.y1) / 2.0);
                let in_rect = cx >= x0 && cx < x1 && cy >= y0 && cy < y1;
                if !in_rect || !(quads.is_empty() || quads.iter().any(|q| quad_contains(q, cx, cy))) {
                    continue;
                }
                let (start, end) = (item.utf16_start, item.utf16_start + item.utf16_len as u32);
                found = Some(found.map_or(TextRange { start, end }, |r| TextRange {
                    start: r.start.min(start),
                    end: r.end.max(end),
                }));
            }
            found
        })
    }
}

impl PageText {
    fn clamp(&self, offset: u32) -> u32 {
        offset.min(self.inner.utf16_len())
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

fn range((start, end): (u32, u32)) -> TextRange {
    TextRange { start, end }
}

pub(crate) fn quad(q: QuadF) -> Quad {
    Quad {
        x0: q.x0 as f64,
        y0: q.y0 as f64,
        x1: q.x1 as f64,
        y1: q.y1 as f64,
        x2: q.x2 as f64,
        y2: q.y2 as f64,
        x3: q.x3 as f64,
        y3: q.y3 as f64,
    }
}

fn bounds(q: &Quad) -> Rect {
    let xs = [q.x0, q.x1, q.x2, q.x3];
    let ys = [q.y0, q.y1, q.y2, q.y3];
    Rect {
        x0: xs.into_iter().fold(f64::INFINITY, f64::min),
        y0: ys.into_iter().fold(f64::INFINITY, f64::min),
        x1: xs.into_iter().fold(f64::NEG_INFINITY, f64::max),
        y1: ys.into_iter().fold(f64::NEG_INFINITY, f64::max),
    }
}

/// Inside when the point is on the same side of all four edges (on an edge counts).
pub(crate) fn quad_contains(q: &Quad, x: f64, y: f64) -> bool {
    let corners = [(q.x0, q.y0), (q.x1, q.y1), (q.x2, q.y2), (q.x3, q.y3)];
    let (mut positive, mut negative) = (false, false);
    for i in 0..4 {
        let (a, b) = (corners[i], corners[(i + 1) % 4]);
        let cross = (b.0 - a.0) * (y - a.1) - (b.1 - a.1) * (x - a.0);
        positive |= cross > 0.0;
        negative |= cross < 0.0;
    }
    positive != negative
}
