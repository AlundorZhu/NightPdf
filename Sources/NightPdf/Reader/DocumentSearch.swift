//
//  DocumentSearch.swift
//  NightPdf
//

import os
import SwiftUI
internal import NightPdfCore

/// Find in document. The core searches, from the reader's page to the last
/// page, then from the first page back round to it; matches arrive in that
/// order, in batches. So the first match is the first at or after the
/// reader, and Next and Previous walk the document from there, wrapping
/// round once it has all been searched.
///
/// The matches stay in the core's `Search`.
@MainActor @Observable
final class DocumentSearch {
    var isActive = false
    var query = ""
    /// The query the results belong to; `query` may have been edited since.
    private(set) var searchedQuery = ""
    /// The matches found so far.
    private(set) var count = 0
    private(set) var currentIndex: Int?
    private(set) var isFinding = false
    /// The search stopped at the core's limit; there are more matches.
    private(set) var isCapped = false
    /// What the document view highlights.
    private(set) var highlights = SearchHighlights()

    /// Scrolls to a match; set by the reader (not a history jump).
    @ObservationIgnored var reveal: ((SearchMatch) -> Void)?
    /// The page the reader is on, where the search starts.
    @ObservationIgnored var startPage: () -> Int = { 0 }
    /// Nil once closed.
    @ObservationIgnored private var document: HayroDocument?
    /// The last search, and the matches it found.
    @ObservationIgnored private(set) var search: Search?
    /// A search ran since the last `end()`, so there are page texts to let go of.
    @ObservationIgnored private var hasSearched = false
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
        document?.core.trim()
        highlights = SearchHighlights(version: highlights.version + 1)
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
        document?.core.dropSearchTexts()
        document = nil
    }

    /// Return in the search field: a new query searches, the same one moves on.
    func submit() {
        let text = normalizedQuery(query: query)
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
        let text = normalizedQuery(query: query)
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
        guard let match = search?.matchAt(index: index) else { return }
        currentIndex = index
        highlights = SearchHighlights(version: highlights.version + 1, search: search, current: match)
        if reveals { reveal?(match) }
    }

    /// The match with some text on either side, for the results list.
    func snippet(for match: SearchMatch) async -> AttributedString? {
        guard let snippet = try? await document?.snippet(for: match) else { return nil }
        var emphasized = AttributedString(snippet.matched)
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
        normalizedQuery(query: query) == searchedQuery
    }

    private func find(_ text: String) {
        clearResults()
        searchedQuery = text
        let firstPage = startPage()
        guard !text.isEmpty, let search = try? document?.core.search(query: text, start: firstPage) else { return }
        self.search = search
        hasSearched = true
        isFinding = true
        let interval = Signposts.signposter.beginInterval("Search")
        Task {
            // An update of a search replaced since can still arrive.
            while let update = try? await search.nextUpdate(), search === self.search {
                if update.count > count {
                    count = update.count
                    highlights.version += 1
                    // The first match at or after the reader's page. A reader who moved on while the search
                    // ran, e.g. followed a link, isn't pulled away to it; it's selected, not shown.
                    if currentIndex == nil { select(0, reveals: startPage() == firstPage) }
                }
                isCapped = update.capped
                if update.done { break }
            }
            guard search === self.search else {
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
        search?.cancel()
        search = nil
        searchedQuery = ""
        count = 0
        currentIndex = nil
        isFinding = false
        isCapped = false
        if highlights.search != nil { highlights = SearchHighlights(version: highlights.version + 1) }
    }
}
