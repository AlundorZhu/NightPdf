//! Find in document. Each page's text is read and scanned on the pool, on every thread at
//! once, from the reader's page to the last, then from the first page back round to it. Line breaks
//! read as spaces, so a phrase that wraps onto the next line is found.

use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

use futures_channel::mpsc::{self, UnboundedReceiver, UnboundedSender};
use futures_util::StreamExt;
use futures_util::lock::Mutex as AsyncMutex;
use parking_lot::Mutex;
use rayon::Yield;
use unicode_normalization::char::{canonical_combining_class, decompose_canonical};

use crate::api::{CoreError, Document, SearchMatch, SearchUpdate, Snippet, TextRange, query};
use crate::pool::{self, POOL};
use crate::results::{Found, Growth, Results, ResultsListing, ResultsPage, ResultsWindow};

/// Every match is kept, so that every one can be reached; this only bounds a search for a single
/// letter in a huge document, at 16 bytes a match.
pub const MAX_RESULTS: usize = 2_000_000;

/// About 1,500 dense pages of UTF-16 text.
pub const TEXT_BUDGET: usize = 8 << 20;

const BATCH_INTERVAL: Duration = Duration::from_millis(100);

/// Each page's text as search sees it, kept while search is open (a new query, like the Mac's
/// search as you type, then needs no text extraction), up to `TEXT_BUDGET`: a longer document's
/// later pages are read again for each query.
#[derive(Default)]
pub struct Texts(Mutex<(HashMap<usize, Arc<[u16]>>, usize)>);

impl Texts {
    pub fn get(&self, page: usize) -> Option<Arc<[u16]>> {
        self.0.lock().0.get(&page).cloned()
    }

    pub fn insert(&self, page: usize, text: Arc<[u16]>) {
        let mut texts = self.0.lock();
        let bytes = text.len() * 2;
        if texts.0.contains_key(&page) || texts.1 + bytes > TEXT_BUDGET {
            return;
        }
        texts.0.insert(page, text);
        texts.1 += bytes;
    }

    pub fn clear(&self) {
        *self.0.lock() = Default::default();
    }

    pub fn size(&self) -> (usize, usize) {
        let texts = self.0.lock();
        (texts.0.len(), texts.1)
    }
}

/// A page's text with each line break (one UTF-16 unit) read as a space: the same length, so
/// ranges in it are ranges in the page's text.
pub fn searchable(utf16: &[u16]) -> Arc<[u16]> {
    utf16.iter().map(|&u| if u == u16::from(b'\n') { u16::from(b' ') } else { u }).collect()
}

pub fn fold(c: char, out: &mut impl FnMut(char)) {
    if c.is_ascii() {
        out(c.to_ascii_lowercase());
        return;
    }
    decompose_canonical(c, |d| {
        if is_diacritic(d) {
            return;
        }
        if d == 'ı' {
            out(d);
            return;
        }
        for lower in d.to_lowercase() {
            for upper in lower.to_uppercase() {
                for folded in upper.to_lowercase() {
                    if !is_diacritic(folded) {
                        out(folded);
                    }
                }
            }
        }
    });
}

fn is_diacritic(c: char) -> bool {
    !matches!(canonical_combining_class(c), 0 | 1 | 7 | 8 | 9) && !('\u{653}'..='\u{655}').contains(&c)
}

/// Trimmed, and with each run of whitespace one space, as page text has it.
pub fn collapsed(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

pub fn fold_query(query: &str) -> Vec<char> {
    let mut folded = Vec::new();
    for c in collapsed(query).chars() {
        fold(c, &mut |f| folded.push(f));
    }
    folded
}

/// Up to `limit` matches on one page, without overlaps.
pub fn find(text: &[u16], query: &[char], limit: usize) -> Vec<TextRange> {
    if query.is_empty() || limit == 0 {
        return Vec::new();
    }
    let mut units: Vec<(usize, usize)> = Vec::new();
    let mut folded: Vec<(char, usize)> = Vec::new();
    let mut offset = 0;
    for c in char::decode_utf16(text.iter().copied()) {
        let c = c.unwrap_or(char::REPLACEMENT_CHARACTER);
        let end = offset + c.len_utf16();
        let unit = units.len();
        let before = folded.len();
        fold(c, &mut |f| folded.push((f, unit)));
        if folded.len() > before {
            units.push((offset, end));
        } else if let Some(last) = units.last_mut() {
            last.1 = end;
        }
        offset = end;
    }
    let starts = |i: usize| i == 0 || folded[i - 1].1 != folded[i].1;
    let ends = |i: usize| i == folded.len() || folded[i].1 != folded[i - 1].1;
    let mut ranges = Vec::new();
    let mut i = 0;
    while i + query.len() <= folded.len() && ranges.len() < limit {
        let end = i + query.len();
        if starts(i) && ends(end) && folded[i..end].iter().map(|f| f.0).eq(query.iter().copied()) {
            ranges.push(TextRange { start: units[folded[i].1].0, end: units[folded[end - 1].1].1 });
            i = end;
        } else {
            i += 1;
        }
    }
    ranges.shrink_to_fit();
    ranges
}

/// The match with some text on either side, whitespace collapsed, cut around the match's own
/// range, so the right occurrence is the bold one.
pub fn snippet(text: &[u16], range: TextRange) -> Snippet {
    let (before, after) = (40, 60);
    let (start, end, len) = (range.start, range.end, text.len());
    if start > end || end > len {
        return Snippet { head: String::new(), matched: String::new(), tail: String::new() };
    }
    let first = start.saturating_sub(before);
    let last = (end + after).min(len);
    let part = |from: usize, to: usize| {
        let mut collapsed = String::new();
        for c in String::from_utf16_lossy(&text[from..to]).chars() {
            if c.is_whitespace() && c != '\u{0B}' && c != '\u{85}' {
                if !collapsed.ends_with(' ') {
                    collapsed.push(' ');
                }
            } else {
                collapsed.push(c);
            }
        }
        collapsed
    };
    let mut head = part(first, start);
    let mut tail = part(end, last);

    // Cutting by characters splits words; drop the partial ones, unless the text was already
    // cut short by the start or end of the page.
    if first == 0 {
        head = head.trim_start_matches(' ').to_owned();
    } else if let Some(space) = head.find(' ') {
        head = format!("…{}", &head[space + 1..]);
    } else {
        head = format!("…{head}");
    }
    if last == len {
        tail = tail.trim_end_matches(' ').to_owned();
    } else if let Some(space) = tail.rfind(' ') {
        tail = format!("{}…", &tail[..space]);
    }
    Snippet { head, matched: part(start, end), tail }
}

/// A search under way. Every pool thread takes pages from it, from `start` to the last page and
/// then from the first page up to `start`; their matches are handed out in that order, about ten
/// times a second, so the UI updates in steps rather than once per page. Stops once `limit` are
/// in; the last update says whether it did.
pub struct Run {
    document: Arc<Document>,
    query: Vec<char>,
    start: usize,
    limit: usize,
    /// The step to search next; step `n` is page `(start + n) % page_count`.
    next_step: AtomicUsize,
    stopped: AtomicBool,
    progress: Mutex<Progress>,
    updates: AsyncMutex<UnboundedReceiver<SearchUpdate>>,
}

struct Progress {
    /// Pages finish out of order; held until the ones before are in.
    done: HashMap<usize, Vec<TextRange>>,
    /// The step to hand out next.
    next: usize,
    /// The pages with matches so far, in the order searched, and the matches they have in all.
    found: Vec<(usize, Vec<TextRange>)>,
    total: usize,
    is_over: bool,
    /// The matches Swift has heard of, and since when.
    sent: usize,
    last_sent: Instant,
    updates: UnboundedSender<SearchUpdate>,
}

impl Progress {
    /// Says how many matches there are; with `done`, for the last time.
    fn send(&mut self, capped: bool, done: bool) {
        let _ = self.updates.unbounded_send(SearchUpdate { count: self.total, capped, done });
        (self.sent, self.last_sent) = (self.total, Instant::now());
        self.is_over = done;
        if done {
            self.updates.close_channel();
        }
    }
}

impl Run {
    pub fn start(document: Arc<Document>, query: &str, start: usize, limit: usize) -> Arc<Self> {
        let (sender, receiver) = mpsc::unbounded();
        let run = Arc::new(Self {
            query: fold_query(query),
            start: start.min(document.page_count().saturating_sub(1)),
            document,
            limit,
            next_step: AtomicUsize::new(0),
            stopped: AtomicBool::new(false),
            progress: Mutex::new(Progress {
                done: HashMap::new(),
                next: 0,
                found: Vec::new(),
                total: 0,
                is_over: false,
                sent: 0,
                last_sent: Instant::now(),
                updates: sender,
            }),
            updates: AsyncMutex::new(receiver),
        });
        if run.query.is_empty() {
            run.progress.lock().send(false, true);
        } else {
            let run = run.clone();
            POOL.spawn_broadcast(move |_| run.search_pages());
        }
        run
    }

    pub async fn next_update(&self) -> Result<SearchUpdate, CoreError> {
        self.updates.lock().await.next().await.ok_or(CoreError::Cancelled)
    }

    /// The match `index` steps into the search.
    pub fn match_at(&self, index: usize) -> Option<SearchMatch> {
        let mut first = 0;
        for (page, ranges) in &self.progress.lock().found {
            if let Some(&range) = ranges.get(index - first) {
                return Some(SearchMatch { id: index, page: *page, range });
            }
            first += ranges.len();
        }
        None
    }

    pub fn ranges(&self, page: usize) -> Vec<TextRange> {
        let progress = self.progress.lock();
        progress.found.iter().find(|found| found.0 == page).map_or_else(Vec::new, |found| found.1.clone())
    }

    pub fn listing(
        &self,
        window: Option<ResultsWindow>,
        current: usize,
        growth: Option<Growth>,
    ) -> Option<ResultsListing> {
        let progress = self.progress.lock();
        let mut first = 0;
        let mut pages: Vec<Found> = Vec::with_capacity(progress.found.len());
        for (page, ranges) in &progress.found {
            pages.push(Found { page: *page, first, count: ranges.len() });
            first += ranges.len();
        }
        // Searched from the reader's page to the end, then from the start.
        let wrap = pages.partition_point(|found| found.page >= self.start);
        pages.rotate_left(wrap);
        let results = Results { pages, start: self.start, is_finding: !progress.is_over };
        let (window, segment, range) = results.listed(window, current, growth)?;
        let (has_earlier, has_later) = (range.start > segment.start, window.last.is_some() && range.end < segment.end);
        let count = results.pages.len();
        let pages = range.map(|at| {
            let Found { page, first, .. } = results.pages[at];
            let ranges = &progress.found[(at + wrap) % count].1;
            let matches = ranges.iter().zip(first..).map(|(&range, id)| SearchMatch { id, page, range });
            ResultsPage { page, matches: matches.collect() }
        });
        Some(ResultsListing { window, pages: pages.collect(), has_earlier, has_later })
    }

    pub fn cancel(&self) {
        self.stopped.store(true, Ordering::Release);
        self.progress.lock().updates.close_channel();
    }

    /// Searches page after page on this pool thread until none is left.
    fn search_pages(&self) {
        loop {
            // Whatever else waits for a thread, like the tiles on screen, goes before the next page.
            while rayon::yield_now() == Some(Yield::Executed) {}
            if self.stopped.load(Ordering::Acquire) {
                return;
            }
            let step = self.next_step.fetch_add(1, Ordering::Relaxed);
            if step >= self.document.page_count() {
                return;
            }
            let found = query(Vec::new(), || self.search_page(self.page(step)));
            self.report(step, found);
        }
    }

    fn page(&self, step: usize) -> usize {
        (self.start + step) % self.document.page_count()
    }

    /// The page's matches, one more than `limit` at most, to tell a full set from a cut-off one.
    fn search_page(&self, page: usize) -> Vec<TextRange> {
        let texts = &self.document.search_texts;
        let text = texts.get(page).or_else(|| {
            let extracted = pool::with_worker(&self.document, |worker| worker.text(page)).ok()??;
            let text = searchable(&extracted.utf16);
            texts.insert(page, text.clone());
            Some(text)
        });
        text.map_or_else(Vec::new, |text| find(&text, &self.query, self.limit.saturating_add(1)))
    }

    fn report(&self, step: usize, found: Vec<TextRange>) {
        let mut progress = self.progress.lock();
        if self.stopped.load(Ordering::Acquire) {
            return;
        }
        progress.done.insert(step, found);
        let mut next = progress.next;
        while let Some(mut ranges) = progress.done.remove(&next) {
            let room = self.limit - progress.total;
            let capped = ranges.len() > room;
            ranges.truncate(room);
            ranges.shrink_to_fit();
            progress.total += ranges.len();
            if !ranges.is_empty() {
                let page = self.page(next);
                progress.found.push((page, ranges));
            }
            next += 1;
            if capped || next == self.document.page_count() {
                self.stopped.store(true, Ordering::Release);
                return progress.send(capped, true);
            }
        }
        progress.next = next;
        if progress.total > progress.sent && progress.last_sent.elapsed() > BATCH_INTERVAL {
            progress.send(false, false);
        }
    }
}
