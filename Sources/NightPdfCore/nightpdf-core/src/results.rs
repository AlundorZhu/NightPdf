//! The results list: a window of pages around the current match, about `ROWS` rows at a time (a list
//! of every match of a common word in a long document would take seconds to show).
//!
//! While the search runs, pages arrive in two places: after the last page searched from the reader's
//! page on, and, once it wraps round, after the last one searched from the first page. Until it is
//! over the window stays on the current match's side of that wrap: the pages above the reader's place
//! stay as they are, and new ones join at the bottom, until the window is full.

use std::ops::Range;

use crate::api::SearchMatch;

/// Matches and page headers listed at a time, give or take a page.
pub const ROWS: usize = 500;

/// A page with matches; the search's match `first` is its first one.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Found {
    pub page: usize,
    pub first: usize,
    pub count: usize,
}

/// The pages listed, by page number.
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Record)]
pub struct ResultsWindow {
    pub first: usize,
    /// None while the window takes in pages as the search finds them.
    pub last: Option<usize>,
    /// Whether the list has a row for earlier pages. Decided with the window, so that the row does
    /// not come or go above the reader's place: it stays while earlier pages may yet be found.
    pub offers_earlier: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum Growth {
    Earlier,
    Later,
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct ResultsPage {
    pub page: usize,
    pub matches: Vec<SearchMatch>,
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct ResultsListing {
    pub window: ResultsWindow,
    pub pages: Vec<ResultsPage>,
    pub has_earlier: bool,
    pub has_later: bool,
}

/// The pages with matches so far, in page order, of a search from page `start`.
pub struct Results {
    pub pages: Vec<Found>,
    pub start: usize,
    pub is_finding: bool,
}

impl Results {
    /// The pages `window` lists, or a new one around match `current`, with `growth` about `ROWS` more
    /// rows. The window comes back as it now stands: it stops taking in pages once it is full or the
    /// search is over.
    pub fn listed(
        &self,
        window: Option<ResultsWindow>,
        current: usize,
        growth: Option<Growth>,
    ) -> Option<(ResultsWindow, Range<usize>, Range<usize>)> {
        let is_new = window.is_none();
        let mut window = window.or_else(|| self.window_around(current))?;
        if let Some(growth) = growth
            && (growth == Growth::Earlier || window.last.is_some())
        {
            let (segment, range) = self.place(&mut window);
            let grown = self.extend(range, &segment, Some(growth));
            match growth {
                Growth::Earlier => window.first = self.pages.get(grown.start)?.page,
                Growth::Later => window.last = Some(self.pages.get(grown.end.checked_sub(1)?)?.page),
            }
        }
        let (segment, range) = self.place(&mut window);
        if is_new || growth == Some(Growth::Earlier) {
            window.offers_earlier = range.start > segment.start || (self.is_finding && window.first > 0);
        }
        Some((window, segment, range))
    }

    fn window_around(&self, current: usize) -> Option<ResultsWindow> {
        let at = self.pages.iter().position(|p| (p.first..p.first + p.count).contains(&current))?;
        let segment = self.segment(self.pages[at].page);
        let range = self.extend(at..at + 1, &segment, None);
        let is_open = self.is_finding && range.end == segment.end;
        let last = (!is_open).then(|| self.pages[range.end - 1].page);
        Some(ResultsWindow { first: self.pages[range.start].page, last, offers_earlier: false })
    }

    /// What a window around `page` may cover: every page once the search is over, before then those
    /// on its side of the pages not searched yet.
    fn segment(&self, page: usize) -> Range<usize> {
        let wrap = self.pages.partition_point(|p| p.page < self.start);
        match (self.is_finding, page >= self.start) {
            (false, _) => 0..self.pages.len(),
            (true, true) => wrap..self.pages.len(),
            (true, false) => 0..wrap,
        }
    }

    /// The window's segment, and the pages of it that it lists.
    fn place(&self, window: &mut ResultsWindow) -> (Range<usize>, Range<usize>) {
        let segment = self.segment(window.first);
        let start = self.pages.partition_point(|p| p.page < window.first).clamp(segment.start, segment.end);
        let end = match window.last {
            Some(last) => self.pages.partition_point(|p| p.page <= last).clamp(start, segment.end),
            None => self.extend(start..start, &segment, Some(Growth::Later)).end,
        };
        if window.last.is_none() && end > start && (end < segment.end || !self.is_finding) {
            window.last = Some(self.pages[end - 1].page);
        }
        (segment, start..end)
    }

    /// `range` with about `ROWS` more rows' pages of `segment`, on one side or alternating on both.
    fn extend(&self, range: Range<usize>, segment: &Range<usize>, growth: Option<Growth>) -> Range<usize> {
        let Range { mut start, mut end } = range;
        let (mut rows, mut goes_back) = (0, true);
        while rows < ROWS {
            let can_go_back = growth != Some(Growth::Later) && start > segment.start;
            let can_go_on = growth != Some(Growth::Earlier) && end < segment.end;
            goes_back = !goes_back;
            if can_go_back && (!can_go_on || goes_back) {
                start -= 1;
                rows += self.pages[start].count + 1;
            } else if can_go_on {
                rows += self.pages[end].count + 1;
                end += 1;
            } else {
                break;
            }
        }
        start..end
    }
}
