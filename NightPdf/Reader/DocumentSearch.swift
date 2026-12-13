//
//  DocumentSearch.swift
//  NightPdf
//

import os
import SwiftUI

nonisolated struct SearchResult: Identifiable, Sendable {
    let id: Int
    let pageIndex: Int
    /// Character range in the page's text.
    let range: NSRange
    /// For the results list; made by the search, which has the page's text at hand.
    let snippet: SearchSnippet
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
/// and is scanned off the main actor; pages are searched a few at a time in
/// parallel, and results arrive in page order, in batches. Line breaks read
/// as spaces, so a phrase that wraps onto the next line is found.
@Observable
final class DocumentSearch {
    var isActive = false
    var query = ""
    /// The query the results belong to; `query` may have been edited since.
    private(set) var searchedQuery = ""
    private(set) var results: [SearchResult] = []
    private(set) var currentIndex: Int?
    private(set) var isFinding = false
    /// The search stopped at `maxResults`; there are more matches.
    private(set) var isCapped = false
    /// What the document view highlights.
    private(set) var highlights = SearchHighlights()

    /// A one-letter query can match hundreds of thousands of times, and each
    /// match is a highlight and a row in the results list.
    nonisolated static let maxResults = 5_000

    /// Scrolls to a match; set by the reader (not a history jump).
    @ObservationIgnored var reveal: ((SearchResult) -> Void)?
    /// The page the reader is on, where the first selected match is looked for.
    @ObservationIgnored var startPage: () -> Int = { 0 }
    /// Page texts as searched, kept while search is open so a new query
    /// doesn't extract them again.
    @ObservationIgnored let strings = PageStrings()
    @ObservationIgnored private let document: HayroDocument
    @ObservationIgnored private var firstPage = 0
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
        document.trim()
        highlights = SearchHighlights(version: highlights.version + 1)
    }

    /// Stops a search under way, for a reader that is going away. Unlike
    /// `end()`, doesn't trim the document, which may be on its way out.
    func cancel() {
        clearResults()
    }

    /// Return in the search field: a new query searches, the same one moves on.
    func submit() {
        let text = Self.normalized(query)
        if text == searchedQuery && !results.isEmpty {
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

    func next() {
        guard !results.isEmpty else { return }
        if let currentIndex {
            select((currentIndex + 1) % results.count)
        } else {
            // Like the first match selected: from where the reader is.
            select(results.firstIndex { $0.pageIndex >= firstPage } ?? 0)
        }
    }

    func previous() {
        guard !results.isEmpty else { return }
        select(((currentIndex ?? 0) - 1 + results.count) % results.count)
    }

    /// Makes a match the current one, and scrolls to it if `reveals`.
    func select(_ index: Int, reveals: Bool = true) {
        guard results.indices.contains(index) else { return }
        currentIndex = index
        let result = results[index]
        highlights.current = (result.pageIndex, result.range)
        highlights.version += 1
        if reveals { reveal?(result) }
    }

    /// The match with some text on either side, for the results list.
    func snippet(for result: SearchResult) -> AttributedString {
        var emphasized = AttributedString(result.snippet.match)
        emphasized.inlinePresentationIntent = .stronglyEmphasized
        return AttributedString(result.snippet.head) + emphasized + AttributedString(result.snippet.tail)
    }

    /// The number of matches, with a "+" when the search stopped at the cap.
    var countText: String {
        "\(results.count.formatted())\(isCapped ? "+" : "")"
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
        guard !text.isEmpty else { return }
        hasSearched = true
        firstPage = startPage()
        isFinding = true
        let generation = generation
        let interval = Signposts.signposter.beginInterval("Search")
        findTask = Task {
            for await batch in Self.matches(of: text, in: document, strings: strings) {
                guard !Task.isCancelled, generation == self.generation else { break }
                add(batch.results)
                if batch.isCapped { isCapped = true }
            }
            guard !Task.isCancelled, generation == self.generation else {
                Signposts.signposter.endInterval("Search", interval, "cancelled")
                return
            }
            Signposts.signposter.endInterval("Search", interval, "\(self.results.count) matches")
            isFinding = false
            if currentIndex == nil && !results.isEmpty {
                select(0, reveals: isReaderWhereSearchStarted)
            }
            let found = results.isEmpty ? "No matches" : results.count == 1 ? "1 match" : "\(countText) matches"
            AccessibilityNotification.Announcement(found).post()
        }
    }

    private func clearResults() {
        findTask?.cancel()
        findTask = nil
        generation += 1
        searchedQuery = ""
        results = []
        currentIndex = nil
        isFinding = false
        isCapped = false
        if !highlights.isEmpty {
            highlights = SearchHighlights(version: highlights.version + 1)
        }
    }

    private func add(_ batch: [SearchResult]) {
        guard !batch.isEmpty else { return }
        let first = results.count
        let numbered = batch.enumerated().map { offset, result in
            SearchResult(id: first + offset, pageIndex: result.pageIndex, range: result.range, snippet: result.snippet)
        }
        results.append(contentsOf: numbered)
        for result in numbered {
            highlights.ranges[result.pageIndex, default: []].append(result.range)
        }
        highlights.version += 1
        // Start from where the reader is, not from page 1.
        if currentIndex == nil, let here = numbered.first(where: { $0.pageIndex >= firstPage }) {
            select(here.id, reveals: isReaderWhereSearchStarted)
        }
    }

    /// A reader who moved on while the search ran, e.g. followed a link,
    /// isn't pulled away to the first match; it's selected, not shown.
    private var isReaderWhereSearchStarted: Bool {
        startPage() == firstPage
    }

    /// Searches the pages a few at a time and yields matches in page order,
    /// about ten times a second, so the UI updates in steps rather than once
    /// per page. Stops once `limit` are in; the last batch says whether it did.
    /// `query` is matched as given (see `normalized(_:)`).
    nonisolated static func matches(
        of query: String, in document: HayroDocument, strings: PageStrings, limit: Int = maxResults
    ) -> AsyncStream<(results: [SearchResult], isCapped: Bool)> {
        AsyncStream { continuation in
            let task = Task.detached(priority: .userInitiated) {
                let pageCount = document.pageCount
                // Enough pages in flight to keep every search thread busy.
                let width = max(2 * (HayroDocument.workerCount - 1), 1)
                var next = 0                    // the page to report next
                var done: [Int: [SearchResult]] = [:]
                var batch: [SearchResult] = []
                var total = 0
                var isCapped = false
                var lastYield = ContinuousClock.now

                await withTaskGroup(of: (Int, [SearchResult]).self) { group in
                    var submitted = 0
                    while submitted < min(width, pageCount) {
                        let page = submitted
                        // One more than fits, to tell a full set from a cut-off one.
                        group.addTask { (page, await matches(of: query, onPage: page, in: document, strings: strings,
                                                             limit: limit + 1)) }
                        submitted += 1
                    }
                    for await (page, found) in group {
                        guard !Task.isCancelled else { break }
                        // Pages finish out of order; hold them until the ones before are in.
                        done[page] = found
                        while !isCapped, let ready = done.removeValue(forKey: next) {
                            let room = limit - total
                            batch += ready.prefix(room)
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
                        if submitted < pageCount {
                            let page = submitted
                            group.addTask { (page, await matches(of: query, onPage: page, in: document,
                                                                 strings: strings, limit: limit + 1)) }
                            submitted += 1
                        }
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
    private nonisolated static func matches(of query: String, onPage page: Int, in document: HayroDocument,
                                            strings: PageStrings, limit: Int) async -> [SearchResult] {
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
        var results: [SearchResult] = []
        var remaining = NSRange(location: 0, length: text.length)
        while results.count < limit {
            let found = text.range(of: query, options: options, range: remaining)
            if found.location == NSNotFound || found.length == 0 { break }
            results.append(SearchResult(id: 0, pageIndex: page, range: found,
                                        snippet: SearchSnippet(range: found, in: text)))
            remaining = NSRange(location: NSMaxRange(found), length: text.length - NSMaxRange(found))
        }
        return results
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
