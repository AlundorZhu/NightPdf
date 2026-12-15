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

/// A match with some text on either side, whitespace collapsed.
nonisolated struct SearchSnippet: Equatable, Sendable {
    let head: String
    let match: String
    let tail: String

    /// Cut around the match's own range, so the right occurrence is the bold one.
    init(range: NSRange, in text: NSString) {
        let before = 40, after = 60
        guard NSMaxRange(range) <= text.length else {
            head = ""; match = ""; tail = ""
            return
        }
        let start = max(range.location - before, 0)
        let end = min(NSMaxRange(range) + after, text.length)
        func part(_ location: Int, _ length: Int) -> String {
            text.substring(with: NSRange(location: location, length: length))
                .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        }
        var head = part(start, range.location - start)
        var tail = part(NSMaxRange(range), end - NSMaxRange(range))

        // Cutting by characters splits words; drop the partial ones, unless
        // the text was already cut short by the start or end of the page.
        if start == 0 {
            while head.hasPrefix(" ") { head.removeFirst() }
        } else if let space = head.firstIndex(of: " ") {
            head = "…" + head[head.index(after: space)...]
        } else {
            head = "…" + head
        }
        if end == text.length {
            while tail.hasSuffix(" ") { tail.removeLast() }
        } else if let space = tail.lastIndex(of: " ") {
            tail = tail[..<space] + "…"
        }
        self.head = head
        self.match = part(range.location, range.length)
        self.tail = tail
    }
}

/// Find in document. Each page's text comes from the core's search lane
/// and is scanned off the main actor, a few pages at a time in parallel.
/// The search starts at the reader's page, goes on to the last page, then
/// from the first page back round to it; matches arrive in that order, in
/// batches. So the first match is the first at or after the reader, and
/// Next and Previous walk the document from there, wrapping round once it
/// has all been searched. Line breaks read as spaces, so a phrase that
/// wraps onto the next line is found.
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
    /// The search stopped at `maxResults`; there are more matches.
    private(set) var isCapped = false
    /// What the document view highlights.
    private(set) var highlights = SearchHighlights()

    /// Every match is kept, so that every one can be reached; this only
    /// bounds a search for a single letter in a huge document, at 16 bytes a
    /// match.
    nonisolated static let maxResults = 2_000_000

    /// Scrolls to a match; set by the reader (not a history jump).
    @ObservationIgnored var reveal: ((SearchResult) -> Void)?
    /// The page the reader is on, where the search starts.
    @ObservationIgnored var startPage: () -> Int = { 0 }
    /// Page texts as searched, kept while search is open so a new query
    /// doesn't extract them again.
    @ObservationIgnored let strings = PageStrings()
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
        MemoryPressure.shared.register(strings)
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
        strings.trim()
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
        document = nil
        strings.trim()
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

    /// The match with some text on either side, for the results list, from
    /// the page's text as searched (read again if search let go of it).
    func snippet(for result: SearchResult) async -> AttributedString? {
        let text: NSString
        if let cached = strings[result.pageIndex] {
            text = cached
        } else {
            guard let page = try? await document?.text(onPage: result.pageIndex, lane: .interactive) else { return nil }
            text = PageStrings.searchable(page.string)
        }
        let snippet = SearchSnippet(range: result.range, in: text)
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
        findTask = Task {
            for await batch in Self.matches(of: text, in: document, strings: strings, from: firstPage) {
                guard !Task.isCancelled, generation == self.generation else { break }
                add(batch.pages)
                if batch.isCapped { isCapped = true }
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

    /// Searches the pages a few at a time, from `start` to the last page and
    /// then from the first page up to `start`, and yields their matches in
    /// that order, about ten times a second, so the UI updates in steps
    /// rather than once per page. Stops once `limit` are in; the last batch
    /// says whether it did. `query` is matched as given (see `normalized(_:)`).
    nonisolated static func matches(
        of query: String, in document: HayroDocument, strings: PageStrings, from start: Int = 0,
        limit: Int = maxResults
    ) -> AsyncStream<(pages: [PageMatches], isCapped: Bool)> {
        AsyncStream { continuation in
            let task = Task.detached(priority: .userInitiated) {
                let pageCount = document.pageCount
                let start = min(max(start, 0), max(pageCount - 1, 0))
                // Enough pages in flight to keep every search thread busy.
                let width = max(2 * (HayroDocument.workerCount - 1), 1)
                var next = 0                    // the step to report next
                var done: [Int: [NSRange]] = [:]   // by step
                var batch: [PageMatches] = []
                var total = 0
                var isCapped = false
                var lastYield = ContinuousClock.now

                await withTaskGroup(of: (Int, [NSRange]).self) { group in
                    // Step `step` searches page `(start + step) % pageCount`.
                    var submitted = 0
                    func submit() {
                        let step = submitted, page = (start + step) % pageCount
                        // One more than fits, to tell a full set from a cut-off one.
                        group.addTask { (step, await matches(of: query, onPage: page, in: document, strings: strings,
                                                             limit: limit + 1)) }
                        submitted += 1
                    }
                    while submitted < min(width, pageCount) { submit() }
                    for await (step, found) in group {
                        guard !Task.isCancelled else { break }
                        // Pages finish out of order; hold them until the ones before are in.
                        done[step] = found
                        while !isCapped, let ready = done.removeValue(forKey: next) {
                            let room = limit - total
                            if !ready.isEmpty && room > 0 {
                                let kept = ready.count <= room ? ready : Array(ready.prefix(room))
                                batch.append(PageMatches(pageIndex: (start + next) % pageCount, ranges: kept))
                            }
                            total += min(ready.count, room)
                            isCapped = ready.count > room
                            next += 1
                        }
                        if isCapped { break }
                        if !batch.isEmpty && ContinuousClock.now - lastYield > .milliseconds(100) {
                            continuation.yield((batch, false))
                            batch = []
                            lastYield = .now
                        }
                        if submitted < pageCount { submit() }
                    }
                    group.cancelAll()
                }
                if !Task.isCancelled && (!batch.isEmpty || isCapped) { continuation.yield((batch, isCapped)) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Up to `limit` matches on one page, without overlaps. The text is
    /// loaded on the search lane; the scan runs here, off the main actor.
    nonisolated static func matches(of query: String, onPage page: Int, in document: HayroDocument,
                                    strings: PageStrings, limit: Int) async -> [NSRange] {
        guard !query.isEmpty, !Task.isCancelled else { return [] }
        let text: NSString
        if let cached = strings[page] {
            text = cached
        } else {
            guard let pageText = try? await document.text(onPage: page, lane: .search) else { return [] }
            text = PageStrings.searchable(pageText.string)
            strings[page] = text
        }
        let options: NSString.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        var ranges: [NSRange] = []
        var remaining = NSRange(location: 0, length: text.length)
        while ranges.count < limit {
            let found = text.range(of: query, options: options, range: remaining)
            if found.location == NSNotFound || found.length == 0 { break }
            ranges.append(found)
            remaining = NSRange(location: NSMaxRange(found), length: text.length - NSMaxRange(found))
        }
        // Kept for as long as the search is open: without the spare room
        // the array grew with.
        guard ranges.capacity > ranges.count else { return ranges }
        return [NSRange](unsafeUninitializedCapacity: ranges.count) { buffer, initialized in
            initialized = buffer.initialize(fromContentsOf: ranges)
        }
    }
}

/// Each page's text as search sees it, kept while search is open (a new query,
/// like the Mac's search as you type, then needs no text extraction), up to
/// `byteBudget`: a longer document's later pages are read again for each
/// query. Given back when search closes or the system runs low on memory,
/// which can come from any thread.
nonisolated final class PageStrings: @unchecked Sendable, MemoryPressure.Trimmable {
    /// About 1,500 dense pages of UTF-16 text.
    static let byteBudget = 8 << 20

    /// NSStrings are immutable, so sharing them across threads is safe.
    private let strings = OSAllocatedUnfairLock<(pages: [Int: NSString], bytes: Int)>(uncheckedState: ([:], 0))

    subscript(page: Int) -> NSString? {
        get { strings.withLockUnchecked { $0.pages[page] } }
        set {
            strings.withLockUnchecked { strings in
                let old = strings.pages[page].map { $0.length * 2 } ?? 0
                let new = newValue.map { $0.length * 2 } ?? 0
                guard newValue == nil || strings.bytes - old + new <= Self.byteBudget else { return }
                strings.pages[page] = newValue
                strings.bytes += new - old
            }
        }
    }

    var count: Int {
        strings.withLockUnchecked { $0.pages.count }
    }

    var bytes: Int {
        strings.withLockUnchecked { $0.bytes }
    }

    func trim() {
        let dropped = strings.withLockUnchecked { strings in
            defer { strings = ([:], 0) }
            return strings.pages
        }
        withExtendedLifetime(dropped) {}   // freed outside the lock
    }

    /// A page's text with each line break (one UTF-16 unit) read as a space:
    /// the same length, so ranges in it are ranges in the page's text.
    static func searchable(_ text: NSString) -> NSString {
        text.replacingOccurrences(of: "\n", with: " ") as NSString
    }
}
