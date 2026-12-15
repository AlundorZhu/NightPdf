//
//  DocumentSearch.swift
//  NightPdf
//

import os
import SwiftUI

/// A match: its page, and its character range in the page's text.
nonisolated struct SearchResult: Identifiable, Equatable, Sendable {
    /// Its place in the search's walk through the document, which starts at
    /// the reader's page: 0 is the first match there or after it.
    let id: Int
    let pageIndex: Int
    let range: NSRange
}

/// One page's matches, in the order they are on the page.
nonisolated struct PageMatches: Equatable, Sendable {
    let pageIndex: Int
    let ranges: [NSRange]
}

/// Find in document. The core searches, from the reader's page to the last
/// page, then from the first page back round to it; matches arrive in that
/// order, in batches. So the first match is the first at or after the
/// reader, and Next and Previous walk the document from there, wrapping
/// round once it has all been searched.
///
/// A match is kept as its range alone, in the highlights; the results list
/// makes the snippets of the rows it shows.
@Observable
final class DocumentSearch {
    var isActive = false
    var query = ""
    /// The query the results belong to; `query` may have been edited since.
    private(set) var searchedQuery = ""
    /// The matches found so far.
    private(set) var count = 0
    /// The pages with matches, in the order searched, each with the index
    /// of its first match. A page's ranges are in `highlights`.
    private(set) var runs: [(pageIndex: Int, first: Int)] = []
    private(set) var currentIndex: Int?
    private(set) var isFinding = false
    /// The search stopped at the core's limit; there are more matches.
    private(set) var isCapped = false
    /// What the document view highlights.
    private(set) var highlights = SearchHighlights()

    /// Scrolls to a match; set by the reader (not a history jump).
    @ObservationIgnored var reveal: ((SearchResult) -> Void)?
    /// The page the reader is on, where the search starts.
    @ObservationIgnored var startPage: () -> Int = { 0 }
    /// Nil once closed.
    @ObservationIgnored private var document: HayroDocument?
    /// The page the search started at.
    @ObservationIgnored private(set) var firstPage = 0
    /// A search ran since the last `end()`, so there are page texts to let go of.
    @ObservationIgnored private var hasSearched = false
    @ObservationIgnored private var findTask: Task<Void, Never>?
    /// Batches already buffered by a cancelled search can still arrive; this
    /// tells them apart from the current search's.
    @ObservationIgnored private var generation = 0

    init(document: HayroDocument) {
        self.document = document
    }

    func begin() {
        isActive = true
    }

    /// Closes search, and lets go of the page texts it read. Trimming also
    /// empties the document's text cache, so the highlights change even when
    /// there were none: that is the view's cue to load its visible text again.
    func end() {
        clearResults()
        isActive = false
        query = ""
        guard hasSearched else { return }
        hasSearched = false
        document?.trim()
        highlights = SearchHighlights(version: highlights.version + 1)
    }

    /// Stops a search under way, for a reader that is going away. Unlike
    /// `end()`, doesn't trim the document, which may be on its way out.
    func cancel() {
        clearResults()
    }

    /// The field was cleared: its matches and their highlights go too.
    /// Search stays open, with the page texts for the next query.
    func clearQuery() {
        query = ""
        clearResults()
    }

    /// The reader is gone: stops the search and lets go of the document and
    /// the page texts read so far. Nothing searches after this.
    func close() {
        clearResults()
        document?.dropSearchTexts()
        document = nil
    }

    /// Return in the search field: a new query searches, the same one moves on.
    func submit() {
        let text = Self.normalized(query)
        if text == searchedQuery && count > 0 {
            next()
        } else {
            find(text)
        }
    }

    /// While typing (the Mac's toolbar field): searches once the text is long
    /// enough to narrow things down, and leaves a query that hasn't changed
    /// alone, where `submit()` would move on. Text too short to search clears
    /// the last query's matches, which no longer go with the field.
    func searchAsTyped() {
        let text = Self.normalized(query)
        guard text != searchedQuery else { return }
        guard text.count >= 2 else {
            if !searchedQuery.isEmpty { clearResults() }
            return
        }
        find(text)
    }

    /// Past the last match found back to the first, and the other way, once
    /// the whole document has been searched; until then the matches before
    /// the reader's page aren't in yet.
    private var wraps: Bool {
        !isFinding && !isCapped
    }

    var canStepForward: Bool {
        count > 0 && ((currentIndex ?? -1) + 1 < count || wraps)
    }

    var canStepBack: Bool {
        count > 0 && ((currentIndex ?? 0) > 0 || wraps)
    }

    func next() {
        guard canStepForward else { return }
        select(currentIndex.map { ($0 + 1) % count } ?? 0)
    }

    func previous() {
        guard canStepBack else { return }
        select(((currentIndex ?? 0) - 1 + count) % count)
    }

    /// Makes a match the current one, and scrolls to it if `reveals`.
    func select(_ index: Int, reveals: Bool = true) {
        guard let result = result(at: index) else { return }
        currentIndex = index
        highlights.current = (result.pageIndex, result.range)
        highlights.version += 1
        if reveals { reveal?(result) }
    }

    /// The match `index` steps into the search.
    func result(at index: Int) -> SearchResult? {
        guard index >= 0, index < count, !runs.isEmpty else { return nil }
        // The last page whose first match is at or before `index`.
        var low = 0, high = runs.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if runs[middle].first <= index { low = middle } else { high = middle - 1 }
        }
        let run = runs[low]
        guard let ranges = highlights.ranges[run.pageIndex], index - run.first < ranges.count else { return nil }
        return SearchResult(id: index, pageIndex: run.pageIndex, range: ranges[index - run.first])
    }

    /// A page of the results list: its matches are `first..<first + count`.
    struct ResultsPage: Identifiable, Equatable {
        let pageIndex: Int
        let first: Int
        let count: Int
        var id: Int { pageIndex }
    }

    /// The pages with matches in page order, for the results list.
    var resultsPages: [ResultsPage] {
        let pages = runs.indices.map { index in
            let end = index + 1 < runs.count ? runs[index + 1].first : count
            return ResultsPage(pageIndex: runs[index].pageIndex, first: runs[index].first, count: end - runs[index].first)
        }
        // Searched from the reader's page to the end, then from the start:
        // the wrap is where the page numbers drop.
        guard let wrap = pages.indices.dropFirst().first(where: { pages[$0].pageIndex < pages[$0 - 1].pageIndex })
        else { return pages }
        return Array(pages[wrap...] + pages[..<wrap])
    }

    /// The match with some text on either side, for the results list.
    func snippet(for result: SearchResult) async -> AttributedString? {
        guard let snippet = await document?.snippet(for: result.range, onPage: result.pageIndex) else { return nil }
        var emphasized = AttributedString(snippet.match)
        emphasized.inlinePresentationIntent = .stronglyEmphasized
        return AttributedString(snippet.head) + emphasized + AttributedString(snippet.tail)
    }

    /// The number of matches, with a "+" when the search stopped at the cap.
    var countText: String {
        "\(count.formatted())\(isCapped ? "+" : "")"
    }

    /// "3 of 120", with a "+" while more may come.
    var statusText: String? {
        guard let currentIndex else { return nil }
        return "\((currentIndex + 1).formatted()) of \(countText)\(isFinding && !isCapped ? "+" : "")"
    }

    /// The results (or the search under way) are for the text in the field,
    /// not for an earlier query it was edited from.
    var isQueryCurrent: Bool {
        Self.normalized(query) == searchedQuery
    }

    /// Trimmed, with each run of whitespace one space, as page text has it.
    nonisolated static func normalized(_ query: String) -> String {
        query.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private func find(_ text: String) {
        clearResults()
        searchedQuery = text
        guard !text.isEmpty, let document else { return }
        hasSearched = true
        firstPage = startPage()
        isFinding = true
        let generation = generation
        let interval = Signposts.signposter.beginInterval("Search")
        let search = document.search(text, from: firstPage)
        findTask = Task {
            while let update = try? await search?.next() {
                guard !Task.isCancelled, generation == self.generation else { break }
                add(update.pages)
                if update.isCapped { isCapped = true }
                if update.isDone { break }
            }
            guard !Task.isCancelled, generation == self.generation else {
                Signposts.signposter.endInterval("Search", interval, "cancelled")
                return
            }
            Signposts.signposter.endInterval("Search", interval, "\(self.count) matches")
            isFinding = false
            let found = count == 0 ? "No matches" : count == 1 ? "1 match" : "\(countText) matches"
            AccessibilityNotification.Announcement(found).post()
        }
    }

    private func clearResults() {
        findTask?.cancel()
        findTask = nil
        generation += 1
        searchedQuery = ""
        count = 0
        runs = []
        currentIndex = nil
        isFinding = false
        isCapped = false
        if !highlights.isEmpty {
            highlights = SearchHighlights(version: highlights.version + 1)
        }
    }

    private func add(_ pages: [PageMatches]) {
        guard !pages.isEmpty else { return }
        var count = count
        var runs = runs
        for page in pages where !page.ranges.isEmpty {
            runs.append((page.pageIndex, count))
            highlights.ranges[page.pageIndex] = page.ranges
            count += page.ranges.count
        }
        self.runs = runs
        self.count = count
        highlights.version += 1
        // The first match at or after the reader's page.
        if currentIndex == nil && count > 0 {
            select(0, reveals: isReaderWhereSearchStarted)
        }
    }

    /// A reader who moved on while the search ran, e.g. followed a link,
    /// isn't pulled away to the first match; it's selected, not shown.
    private var isReaderWhereSearchStarted: Bool {
        startPage() == firstPage
    }
}
