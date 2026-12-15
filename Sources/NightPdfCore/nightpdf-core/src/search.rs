//! Find in document. Each page's text is read on the pool's `Search` lane and scanned there, a
//! few pages at a time in parallel. The search starts at the reader's page, goes on to the last
//! page, then from the first page back round to it; matches arrive in that order, in batches
//! about ten times a second. Line breaks read as spaces, so a phrase that wraps onto the next
//! line is found.

use std::collections::HashMap;
use std::future::Future;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::task::{Context, Poll, Waker};
use std::time::{Duration, Instant};

use unicode_normalization::char::{canonical_combining_class, decompose_canonical};

use crate::api::{CancelToken, CoreError, PageMatches, SearchUpdate, Snippet, TextRange, query};
use crate::doc;
use crate::pool::{Lane, ThreadState, pool};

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
pub struct Texts(Mutex<(HashMap<u32, Arc<[u16]>>, usize)>);

impl Texts {
    fn lock(&self) -> MutexGuard<'_, (HashMap<u32, Arc<[u16]>>, usize)> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub fn get(&self, page: u32) -> Option<Arc<[u16]>> {
        self.lock().0.get(&page).cloned()
    }

    pub fn insert(&self, page: u32, text: Arc<[u16]>) {
        let mut texts = self.lock();
        let bytes = text.len() * 2;
        if texts.0.contains_key(&page) || texts.1 + bytes > TEXT_BUDGET {
            return;
        }
        texts.0.insert(page, text);
        texts.1 += bytes;
    }

    pub fn clear(&self) {
        let dropped = std::mem::take(&mut *self.lock());
        drop(dropped);
    }

    pub fn size(&self) -> (usize, usize) {
        let texts = self.lock();
        (texts.0.len(), texts.1)
    }
}

/// A page's text with each line break (one UTF-16 unit) read as a space: the same length, so
/// ranges in it are ranges in the page's text.
pub fn searchable(utf16: &[u16]) -> Arc<[u16]> {
    utf16.iter().map(|&u| if u == u16::from(b'\n') { u16::from(b' ') } else { u }).collect()
}

/// Trimmed, with each run of whitespace one space, as page text has it.
pub fn normalized(query: &str) -> String {
    query.split_whitespace().collect::<Vec<_>>().join(" ")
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

pub fn fold_query(query: &str) -> Vec<char> {
    let mut folded = Vec::new();
    for c in normalized(query).chars() {
        fold(c, &mut |f| folded.push(f));
    }
    folded
}

/// Up to `limit` matches on one page, without overlaps.
pub fn find(text: &[u16], query: &[char], limit: usize) -> Vec<TextRange> {
    if query.is_empty() || limit == 0 {
        return Vec::new();
    }
    let mut units: Vec<(u32, u32)> = Vec::new();
    let mut folded: Vec<(char, u32)> = Vec::new();
    let mut offset = 0u32;
    for c in char::decode_utf16(text.iter().copied()) {
        let c = c.unwrap_or(char::REPLACEMENT_CHARACTER);
        let end = offset + c.len_utf16() as u32;
        let unit = units.len() as u32;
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
            ranges.push(TextRange { start: units[folded[i].1 as usize].0, end: units[folded[end - 1].1 as usize].1 });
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
    let (start, end, len) = (range.start as usize, range.end as usize, text.len());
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

/// A search under way: the pages a few at a time, from `start` to the last page and then from
/// the first page up to `start`, their matches handed out in that order, about ten times a
/// second, so the UI updates in steps rather than once per page. Stops once `limit` are in; the
/// last update says whether it did.
pub struct Run {
    id: u64,
    doc: Arc<doc::Document>,
    texts: Arc<Texts>,
    query: Vec<char>,
    start: u32,
    pages: u32,
    limit: usize,
    cancelled: AtomicBool,
    state: Mutex<State>,
}

struct State {
    /// Step `step` searches page `(start + step) % pages`.
    submitted: u32,
    /// The step to report next.
    next: u32,
    /// Pages finish out of order; held until the ones before are in.
    done: HashMap<u32, Vec<TextRange>>,
    total: usize,
    capped: bool,
    finished: bool,
    batch: Vec<PageMatches>,
    last_batch: Instant,
    ready: Vec<PageMatches>,
    in_flight: HashMap<u32, Arc<CancelToken>>,
    waker: Option<Waker>,
}

impl Run {
    pub fn start(
        id: u64,
        doc: Arc<doc::Document>,
        texts: Arc<Texts>,
        query: &str,
        start: u32,
        limit: usize,
    ) -> Arc<Self> {
        let pages = doc.page_count();
        let query = fold_query(query);
        let run = Arc::new(Self {
            id,
            doc,
            texts,
            start: start.min(pages.saturating_sub(1)),
            pages,
            limit,
            cancelled: AtomicBool::new(false),
            state: Mutex::new(State {
                submitted: 0,
                next: 0,
                done: HashMap::new(),
                total: 0,
                capped: false,
                finished: query.is_empty() || pages == 0,
                batch: Vec::new(),
                last_batch: Instant::now(),
                ready: Vec::new(),
                in_flight: HashMap::new(),
                waker: None,
            }),
            query,
        });
        // Enough pages in flight to keep every search thread busy.
        let width = (2 * pool().thread_count().saturating_sub(1)).max(1) as u32;
        let steps: Vec<u32> = {
            let mut state = run.lock();
            if state.finished {
                Vec::new()
            } else {
                state.submitted = width.min(pages);
                (0..state.submitted).collect()
            }
        };
        for step in steps {
            run.submit(step);
        }
        run
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub fn next_update(self: &Arc<Self>) -> Next {
        Next(self.clone())
    }

    pub fn cancel(&self) {
        self.cancelled.store(true, Ordering::Release);
        let (tokens, waker) = {
            let mut state = self.lock();
            (std::mem::take(&mut state.in_flight), state.waker.take())
        };
        for token in tokens.into_values() {
            token.cancel();
        }
        if let Some(waker) = waker {
            waker.wake();
        }
    }

    fn submit(self: &Arc<Self>, step: u32) {
        let token = CancelToken::new();
        {
            let mut state = self.lock();
            if state.finished || self.cancelled.load(Ordering::Acquire) {
                return;
            }
            state.in_flight.insert(step, token.clone());
        }
        let job = PageJob { run: self.clone(), step, reported: false };
        drop(pool().run_async(Lane::Search, Some(token), move |ts| {
            let mut job = job;
            let found = query(Vec::new(), || job.run.scan(ts, job.step));
            job.reported = true;
            job.run.finish(job.step, found);
            Ok(())
        }));
    }

    /// The step's page's matches, one more than `limit` at most, to tell a full set from a
    /// cut-off one.
    fn scan(&self, ts: &mut ThreadState, step: u32) -> Vec<TextRange> {
        let page = (self.start + step) % self.pages;
        let text = match self.texts.get(page) {
            Some(text) => text,
            None => {
                let Ok(Some(extracted)) = ts.worker(self.id, &self.doc).guarded(|worker| worker.text(page)) else {
                    return Vec::new();
                };
                let text = searchable(&extracted.utf16);
                self.texts.insert(page, text.clone());
                text
            }
        };
        find(&text, &self.query, self.limit.saturating_add(1))
    }

    fn finish(self: &Arc<Self>, step: u32, found: Vec<TextRange>) {
        if self.cancelled.load(Ordering::Acquire) {
            return;
        }
        let (next_step, stopped, waker) = {
            let mut state = self.lock();
            if state.finished {
                return;
            }
            state.in_flight.remove(&step);
            state.done.insert(step, found);
            while !state.capped {
                let next = state.next;
                let Some(mut ready) = state.done.remove(&next) else { break };
                let room = self.limit - state.total;
                let count = ready.len();
                if !ready.is_empty() && room > 0 {
                    if count > room {
                        ready.truncate(room);
                        ready.shrink_to_fit();
                    }
                    state.batch.push(PageMatches { page: (self.start + next) % self.pages, ranges: ready });
                }
                state.total += count.min(room);
                state.capped = count > room;
                state.next += 1;
            }
            let mut next_step = None;
            let mut stopped = Vec::new();
            if state.capped || state.next == self.pages {
                state.finished = true;
                stopped = state.in_flight.drain().map(|(_, token)| token).collect();
                let batch = std::mem::take(&mut state.batch);
                state.ready.extend(batch);
            } else {
                if !state.batch.is_empty() && state.last_batch.elapsed() > BATCH_INTERVAL {
                    let batch = std::mem::take(&mut state.batch);
                    state.ready.extend(batch);
                    state.last_batch = Instant::now();
                }
                if state.submitted < self.pages {
                    next_step = Some(state.submitted);
                    state.submitted += 1;
                }
            }
            let waker = if state.ready.is_empty() && !state.finished { None } else { state.waker.take() };
            (next_step, stopped, waker)
        };
        for token in stopped {
            token.cancel();
        }
        if let Some(step) = next_step {
            self.submit(step);
        }
        if let Some(waker) = waker {
            waker.wake();
        }
    }

    fn abandon(&self) {
        if self.cancelled.load(Ordering::Acquire) {
            return;
        }
        let waker = {
            let mut state = self.lock();
            if state.finished {
                return;
            }
            state.finished = true;
            let batch = std::mem::take(&mut state.batch);
            state.ready.extend(batch);
            state.waker.take()
        };
        if let Some(waker) = waker {
            waker.wake();
        }
    }
}

struct PageJob {
    run: Arc<Run>,
    step: u32,
    reported: bool,
}

impl Drop for PageJob {
    fn drop(&mut self) {
        if !self.reported {
            self.run.abandon();
        }
    }
}

pub struct Next(Arc<Run>);

impl Future for Next {
    type Output = Result<SearchUpdate, CoreError>;

    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        let run = &self.0;
        let mut state = run.lock();
        if run.cancelled.load(Ordering::Acquire) {
            return Poll::Ready(Err(CoreError::Cancelled));
        }
        if state.ready.is_empty() && !state.finished {
            state.waker = Some(cx.waker().clone());
            return Poll::Pending;
        }
        Poll::Ready(Ok(SearchUpdate {
            pages: std::mem::take(&mut state.ready),
            capped: state.capped,
            done: state.finished,
        }))
    }
}

pub fn extracted_snippet(
    ts: &mut ThreadState,
    id: u64,
    doc: &Arc<doc::Document>,
    page: u32,
    range: TextRange,
) -> Result<Snippet, CoreError> {
    let text = ts
        .worker(id, doc)
        .guarded(|worker| worker.text(page))
        .map_err(|message| CoreError::Failed { message })?
        .ok_or(CoreError::PageRange)?;
    Ok(snippet(&searchable(&text.utf16), range))
}
