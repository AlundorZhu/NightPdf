//! Test hooks; not exported to Swift. The internals behind the API (caches, text items and lines)
//! and a worker on the calling thread, which runs what a pool thread runs with any render flags.

use std::sync::{Arc, Weak};

use hayro::hayro_syntax::Pdf;

use crate::api::{CoreError, Document, PageText, Search, Snippet, TextRange};
use crate::pool::{self, POOL};
use crate::render;

pub use crate::doc::DECODED_BUDGET;
pub use crate::api::{LINK_PAGES, TEXT_PAGES};
pub use crate::search::{MAX_RESULTS, TEXT_BUDGET, Texts};
pub use crate::types::*;
pub use crate::worker::GLYPH_BUDGET;

/// Decoded page content the document's current parse holds.
pub fn decoded_bytes(document: &Document) -> usize {
    document.inner.decoded_bytes()
}

/// A weak reference to the document's current parse, to check that trims free it.
pub fn current_pdf(document: &Document) -> Weak<Pdf> {
    Arc::downgrade(&document.inner.pdf())
}

/// Makes the document's worker on every pool thread; returns how many threads.
pub fn make_workers(document: &Document) -> usize {
    POOL.broadcast(|_| pool::with_worker(document, |_| ())).len()
}

/// The glyph bytes of the document's worker on each pool thread that has one.
pub fn glyph_cache_bytes(document: &Document) -> Vec<usize> {
    let (sender, bytes) = std::sync::mpsc::channel();
    let id = document.id;
    pool::change_workers(move |workers| {
        if let Some(worker) = workers.get(&id) {
            let _ = sender.send(worker.glyph_cache_bytes());
        }
    });
    bytes.iter().collect()
}

/// What a call answers when the core panics on a pool thread.
pub fn panic_on_the_pool(document: &Document) -> Result<(), CoreError> {
    POOL.install(|| pool::with_worker(document, |_| panic!("boom on the pool")))
}

/// Runs `body` inside the guard of the throwing exports.
pub fn guarded<T>(body: impl FnOnce() -> Result<T, CoreError>) -> Result<T, CoreError> {
    crate::api::guarded(body)
}

/// Runs `body` inside the guard of the non-throwing exports.
pub fn query<T>(empty: T, body: impl FnOnce() -> T) -> T {
    crate::api::query(empty, body)
}

/// The pages whose text and links are kept, the least recently used first.
pub fn kept_pages(document: &Document) -> (Vec<u32>, Vec<u32>) {
    (document.texts.lock().iter().rev().map(|(&page, _)| page).collect(), document.links.lock().iter().rev().map(|(&page, _)| page).collect())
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
pub fn search(document: &Arc<Document>, query: &str, start: u32, limit: usize) -> Arc<Search> {
    Arc::new(Search(crate::search::Run::start(document.clone(), query, start, limit)))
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

    /// Renders the tile into `out`; `Failed` for a tile past the limits, a buffer of another size
    /// or a caught panic. On an error the buffer holds paper.
    pub fn render(&mut self, tile: &TileRequest, out: &mut [u8]) -> Result<(), CoreError> {
        let failed = |message| CoreError::Failed { message };
        let result = match render::checked_len(tile) {
            Some(len) if len == out.len() => {
                self.0.guarded(|worker| render::render(worker, tile, out)).map_err(failed).flatten()
            }
            _ => Err(failed("a bad tile".into())),
        };
        if result.is_err() {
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
