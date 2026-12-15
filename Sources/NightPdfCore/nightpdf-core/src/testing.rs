//! Test hooks; not exported to Swift. The internal results behind the API (page infos, links and
//! outline before conversion, text items and lines) and a worker on the calling thread, which
//! runs what a pool thread runs with any render flags.

use std::sync::{Arc, Weak};

use hayro::hayro_syntax::Pdf;

use crate::api::{CoreError, Document, PageText, Search, Snippet, TextRange};
use crate::nav::Nav;
use crate::pool::pool;
use crate::render;

pub use crate::doc::DECODED_BUDGET;
pub use crate::kept::{LINK_PAGES, TEXT_PAGES};
pub use crate::search::{MAX_RESULTS, TEXT_BUDGET, Texts};
pub use crate::types::*;
pub use crate::worker::GLYPH_BUDGET;

/// The pool's key for the document's workers.
pub fn id(document: &Document) -> u64 {
    document.id
}

/// Decoded page content the document's current parse holds.
pub fn decoded_bytes(document: &Document) -> usize {
    document.inner.decoded_bytes()
}

/// A weak reference to the document's current parse, to check that trims free it.
pub fn current_pdf(document: &Document) -> Weak<Pdf> {
    Arc::downgrade(&document.inner.pdf())
}

/// Makes the document's worker on every started pool thread; returns how many threads.
pub fn make_workers(document: &Document) -> usize {
    let (id, inner) = (document.id, document.inner.clone());
    pool()
        .on_every_thread(move |ts| {
            ts.worker(id, &inner);
        })
        .map_or(0, |made| made.len())
}

/// The glyph bytes of the document's worker on each started pool thread that has one.
pub fn glyph_cache_bytes(document: &Document) -> Vec<usize> {
    let id = document.id;
    let answers = pool().on_every_thread(move |ts| ts.existing_worker(id).map(|w| w.glyph_cache_bytes()));
    answers.unwrap_or_default().into_iter().flatten().collect()
}

/// Runs `body` inside the guard of the throwing exports.
pub fn guarded<T>(body: impl FnOnce() -> Result<T, CoreError>) -> Result<T, CoreError> {
    crate::api::guarded(body)
}

/// Runs `body` inside the guard of the non-throwing exports.
pub fn query<T>(empty: T, body: impl FnOnce() -> T) -> T {
    crate::api::query(empty, body)
}

/// Every page's info, as computed at open.
pub fn page_infos(document: &Document) -> Vec<PageInfo> {
    document.inner.infos.clone()
}

/// The page's links as `Document::links` reads them, before conversion: the links, their quads
/// and the string table of their URIs.
pub fn links(document: &Document, page: u32) -> (Vec<RawLink>, Vec<QuadF>, Vec<u8>) {
    let pdf = document.inner.pdf();
    Nav::new(&document.inner, &pdf).links(page as usize)
}

/// The outline as `Document::outline` reads it, before conversion: the entries in pre-order with
/// their depths, and the string table of their titles and URIs.
pub fn outline(document: &Document) -> (Vec<RawOutlineItem>, Vec<u8>) {
    let pdf = document.inner.pdf();
    Nav::new(&document.inner, &pdf).outline()
}

pub fn kept_pages(document: &Document) -> (Vec<u32>, Vec<u32>) {
    (document.texts.pages(), document.links.pages())
}

/// The page text's UTF-16 units, unpaired surrogates included.
pub fn utf16(text: &PageText) -> Vec<u16> {
    text.inner.utf16.clone()
}

/// The page text's characters, in text order.
pub fn items(text: &PageText) -> Vec<TextItem> {
    text.inner.items.clone()
}

/// The page text's lines, in text order.
pub fn lines(text: &PageText) -> Vec<TextLine> {
    text.inner.lines.clone()
}

/// A search like `Document::search` that stops at `limit` matches.
pub fn search(document: &Document, query: &str, start: u32, limit: usize) -> Arc<Search> {
    let run = crate::search::Run::start(document.id, document.inner.clone(), document.search_texts.clone(), query, start, limit);
    Arc::new(Search(run))
}

/// The pages whose text searches keep, and their bytes.
pub fn search_texts(document: &Document) -> (usize, usize) {
    document.search_texts.size()
}

/// The matches of `query` in a page's `text`, as a search finds them.
pub fn find(text: &str, query: &str) -> Vec<TextRange> {
    let utf16: Vec<u16> = text.encode_utf16().collect();
    crate::search::find(&crate::search::searchable(&utf16), &crate::search::fold_query(query), usize::MAX)
}

/// `text` as matching sees it, line breaks as spaces.
pub fn folded(text: &str) -> String {
    let mut folded = String::new();
    for c in text.chars() {
        crate::search::fold(if c == '\n' { ' ' } else { c }, &mut |f| folded.push(f));
    }
    folded
}

/// The query as matching sees it.
pub fn folded_query(query: &str) -> String {
    crate::search::fold_query(query).into_iter().collect()
}

/// The snippet a results list shows for `range` of a page's `text`.
pub fn snippet(text: &str, range: TextRange) -> Snippet {
    let utf16: Vec<u16> = text.encode_utf16().collect();
    crate::search::snippet(&crate::search::searchable(&utf16), range)
}

/// A worker for a document on the calling thread, outside the pool: one worker's caches, a stack
/// of the caller's size and any `RENDER_*` flags. Like the pool's workers it never leaves its
/// thread.
pub struct Worker(crate::worker::Worker);

impl Worker {
    pub fn new(document: &Document) -> Self {
        Self(crate::worker::Worker::new(document.inner.clone()))
    }

    /// Renders the tile into `out`, which must be exactly its size: `OK`, `ERR_ARGUMENT` for a
    /// tile past the limits or a buffer of another size, or `ERR_PAGE_RANGE`; the message of a
    /// caught panic as `Err`. On anything but `OK` the buffer holds paper.
    pub fn render(&mut self, tile: &TileRequest, out: &mut [u8]) -> Result<i32, String> {
        let result = match render::checked_len(tile) {
            Some(len) if len == out.len() => self.0.guarded(|worker| render::render(worker, tile, out)),
            _ => Ok(ERR_ARGUMENT),
        };
        if result != Ok(OK) {
            render::fill_paper(out, tile.flags);
        }
        result
    }

    /// The page's text (None when `page` is out of range), or the message of a caught panic.
    pub fn text(&mut self, page: u32) -> Result<Option<Arc<PageText>>, String> {
        let text = self.0.guarded(|worker| worker.text(page))?;
        Ok(text.map(|inner| Arc::new(PageText { page, inner })))
    }

    /// Drops the caches and render buffers; the next call rebuilds them from the current parse.
    pub fn trim(&mut self) {
        self.0.trim();
    }

    pub fn glyph_cache_bytes(&self) -> usize {
        self.0.glyph_cache_bytes()
    }
}

// Workers hold hayro's single-threaded caches: they must not be `Send`. This fails to compile
// (the call is ambiguous) once `Worker` is `Send`.
const _: fn() = || {
    trait AmbiguousIfSend<A> {
        fn check() {}
    }
    impl<T: ?Sized> AmbiguousIfSend<()> for T {}
    impl<T: ?Sized + Send> AmbiguousIfSend<u8> for T {}
    <crate::worker::Worker as AmbiguousIfSend<_>>::check();
};
