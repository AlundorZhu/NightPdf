//
//  DocumentSearchTests.swift
//  NightPdfTests
//

import Foundation
import Testing
@testable import NightPdf

/// The search engine on generated pages: matches across line breaks, case
/// and accents, caps, page order, and the search's own state.
@Suite(.timeLimit(.minutes(1)))
nonisolated struct DocumentSearchTests {
    /// One 612 x 792 page per entry, each line of it shown 30 pt below the
    /// last in 24 pt Helvetica (WinAnsi: `\351` is é).
    private static func pages(_ pages: [[String]]) -> Data {
        let page = "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 << /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >> >> >> /Contents {0} 0 R >>"
        return TestPDF.make(pages: pages.map { _ in page }, extras: pages.map { lines in
            let shown = lines.map { "(\($0)) Tj 0 -30 Td" }.joined(separator: " ")
            return [TestPDF.stream("BT /F1 24 Tf 72 700 Td \(shown) ET")]
        })
    }

    /// The matches as the stream yields them, one result per match.
    private static func search(_ query: String, in data: Data, strings: PageStrings = PageStrings(), from start: Int = 0,
                               limit: Int = DocumentSearch.maxResults) async throws
        -> (results: [SearchResult], isCapped: Bool, document: HayroDocument) {
        let document = try HayroDocument(data: data)
        var results: [SearchResult] = []
        var isCapped = false
        for await batch in DocumentSearch.matches(of: DocumentSearch.normalized(query), in: document,
                                                  strings: strings, from: start, limit: limit) {
            for page in batch.pages {
                results += page.ranges.map { SearchResult(id: results.count, pageIndex: page.pageIndex, range: $0) }
            }
            isCapped = isCapped || batch.isCapped
        }
        return (results, isCapped, document)
    }

    /// Waits for the search under way to finish.
    @MainActor
    private static func finish(_ search: DocumentSearch) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while search.isFinding && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!search.isFinding)
    }

    @Test func phrasesMatchAcrossLineBreaks() async throws {
        let data = Self.pages([["Wear goggles for night", "vision at the lake."]])
        let found = try await Self.search("night vision", in: data)
        #expect(found.results.count == 1)
        let result = try #require(found.results.first)
        let text = try await found.document.text(onPage: 0, lane: .interactive)
        #expect(text.string.substring(with: result.range) == "night\nvision", "the range is in the page's own text")
        #expect(SearchSnippet(range: result.range, in: PageStrings.searchable(text.string)).match == "night vision")

        // However the query is spaced or cased.
        #expect(try await Self.search("  NIGHT \t vision ", in: data).results.map(\.range) == [result.range])
        #expect(try await Self.search("night  vision at", in: data).results.count == 1)
        #expect(try await Self.search("nightvision", in: data).results.isEmpty)
    }

    @Test func ignoresCaseAndAccents() async throws {
        let data = Self.pages([["Seats are r\\351serv\\351 tonight."]])
        #expect(try await Self.search("reserve", in: data).results.count == 1)
        #expect(try await Self.search("RÉSERVÉ", in: data).results.count == 1)
        #expect(try await Self.search("TONIGHT", in: data).results.count == 1)
        #expect(try await Self.search("Night", in: data).results.count == 1)
    }

    @Test func matchesDoNotOverlap() async throws {
        let found = try await Self.search("aa", in: Self.pages([["aaaaa"]]))
        #expect(found.results.map(\.range) == [NSRange(location: 0, length: 2), NSRange(location: 2, length: 2)])
    }

    @Test func stopsAtTheLimitAndSaysSo() async throws {
        let data = Self.pages([["night night night"], ["night night"]])
        let all = try await Self.search("night", in: data)
        #expect(all.results.count == 5 && !all.isCapped)
        let exact = try await Self.search("night", in: data, limit: 5)
        #expect(exact.results.count == 5 && !exact.isCapped)
        let capped = try await Self.search("night", in: data, limit: 4)
        #expect(capped.results.count == 4 && capped.isCapped)
        #expect(capped.results.map(\.pageIndex) == [0, 0, 0, 1])
    }

    /// Pages are searched several at a time; results still come in page order.
    @Test func resultsComeInPageOrder() async throws {
        let counts = (0..<40).map { $0 % 3 }
        let data = Self.pages(counts.map { count in [Array(repeating: "night", count: count).joined(separator: " ") + " end"] })
        let strings = PageStrings()
        let found = try await Self.search("night", in: data, strings: strings)
        #expect(found.results.count == counts.reduce(0, +))
        let order = found.results.map { [$0.pageIndex, $0.range.location] }
        #expect(order == order.sorted { $0.lexicographicallyPrecedes($1) })
        #expect((0..<40).map { page in found.results.filter { $0.pageIndex == page }.count } == counts)
        #expect(strings.count == 40, "every page's text is kept for the next query")
    }

    /// The stream starts at the given page, goes on to the last one, then
    /// from the first page back round to it.
    @Test func searchesFromTheStartPageAndWrapsRound() async throws {
        let data = Self.pages((0..<5).map { ["night \($0)"] })
        let found = try await Self.search("night", in: data, from: 3)
        #expect(found.results.map(\.pageIndex) == [3, 4, 0, 1, 2])
        let capped = try await Self.search("night", in: data, from: 3, limit: 3)
        #expect(capped.isCapped && capped.results.map(\.pageIndex) == [3, 4, 0])
    }

    /// A common word deep in a long document: the search starts at the
    /// reader's page, every match can be reached, and stepping wraps round
    /// the whole document, Previous from the first match going to the one
    /// just before the reader's page.
    @MainActor
    @Test func everyMatchOfADeepSearchIsReachable() async throws {
        let line = Array(repeating: "night", count: 5).joined(separator: " ")
        let pages = 60, perPage = 100   // 6,000 matches: more than the search used to keep
        let document = try HayroDocument(data: Self.pages(Array(repeating: Array(repeating: line, count: 20), count: pages)))
        let search = DocumentSearch(document: document)
        var revealed: [Int] = []
        search.reveal = { revealed.append($0.pageIndex) }
        search.startPage = { 50 }
        search.begin()
        search.query = "night"
        search.submit()
        try await Self.finish(search)

        #expect(search.count == pages * perPage && !search.isCapped)
        #expect(search.statusText == "1 of \((pages * perPage).formatted())")
        #expect(search.currentIndex == 0 && search.result(at: 0)?.pageIndex == 50)
        #expect(revealed == [50])
        #expect(Set((0..<search.count).compactMap { search.result(at: $0)?.pageIndex }) == Set(0..<pages))

        search.previous()
        let index = try #require(search.currentIndex)
        let last = try #require(search.result(at: index))
        #expect(last.id == search.count - 1 && last.pageIndex == 49)
        #expect(last.range == search.highlights.ranges[49]?.last)
        search.next()
        #expect(search.currentIndex == 0)
        search.select(search.count - 1 - perPage * 49)   // the last match on page 0
        #expect(search.result(at: search.currentIndex!)?.pageIndex == 0)
        search.next()
        #expect(search.result(at: search.currentIndex!)?.pageIndex == 1)

        // The results list's pages are in page order.
        let listed = search.resultsPages
        try #require(listed.map(\.pageIndex) == Array(0..<pages))
        #expect(listed.allSatisfy { $0.count == perPage })
        #expect(listed[50].first == 0 && listed[0].first == perPage * 10)
        search.end()
    }

    /// Matches are kept as ranges only, without the spare room their arrays
    /// grew with.
    @MainActor
    @Test func matchesAreKeptCompactly() async throws {
        let line = Array(repeating: "every element", count: 2).joined(separator: " ")
        let document = try HayroDocument(data: Self.pages(Array(repeating: Array(repeating: line, count: 20), count: 4)))
        let search = DocumentSearch(document: document)
        search.begin()
        search.query = "e"
        search.submit()
        try await Self.finish(search)
        #expect(search.count == 4 * 20 * 2 * 5)   // 200 a page, in an array grown to room for 318
        for ranges in search.highlights.ranges.values {
            #expect(ranges.capacity <= ranges.count + ranges.count / 8 + 4, "\(ranges.count) ranges in room for \(ranges.capacity)")
        }
        #expect(MemoryLayout<SearchResult>.size <= 32, "made when needed, not kept")
        search.end()
    }

    /// Clearing the field drops the matches and their highlights, and
    /// leaves search open with its page texts.
    @MainActor
    @Test func clearingTheQueryClearsTheMatches() async throws {
        let search = DocumentSearch(document: try HayroDocument(data: Self.pages([["a night out"], ["night"]])))
        search.begin()
        search.query = "night"
        search.submit()
        try await Self.finish(search)
        #expect(search.count == 2 && !search.highlights.isEmpty && search.statusText != nil)
        let version = search.highlights.version
        search.clearQuery()
        #expect(search.query.isEmpty && search.searchedQuery.isEmpty)
        #expect(search.count == 0 && search.currentIndex == nil && search.statusText == nil)
        #expect(search.highlights.isEmpty && search.highlights.version > version)
        #expect(search.isActive && search.strings.count == 2)
        search.end()
    }

    @Test func pageStringsTrimToEmpty() {
        let strings = PageStrings()
        strings[0] = "night"
        strings[3] = "vision"
        #expect(strings.count == 2 && strings[3] == "vision")
        strings.trim()
        #expect(strings.count == 0 && strings[0] == nil)
        #expect(PageStrings.searchable("a\nb\nc") == "a b c")
    }

    /// However long the document, the kept texts stay within their budget;
    /// pages past it are read again by the next query.
    @Test func pageStringsStayWithinBudget() {
        let strings = PageStrings()
        let page = String(repeating: "night vision ", count: 400) as NSString   // 10.4 KB of UTF-16
        for index in 0..<2_000 { strings[index] = page }
        #expect(strings.bytes <= PageStrings.byteBudget)
        #expect(strings.count == PageStrings.byteBudget / (page.length * 2))
        #expect(strings[0] == page && strings[1_999] == nil)
        strings[0] = nil
        strings[1_999] = page
        #expect(strings[1_999] == page && strings.bytes <= PageStrings.byteBudget)
    }

    /// The first match selected is the first on or after the reader's page;
    /// ending the search drops its matches and page texts.
    @MainActor
    @Test func selectsFromTheReadersPageAndEndsClean() async throws {
        let document = try HayroDocument(data: Self.pages(Array(repeating: ["a night out"], count: 40)))
        let search = DocumentSearch(document: document)
        var revealed: [SearchResult] = []
        search.reveal = { revealed.append($0) }
        search.startPage = { 25 }
        search.begin()
        search.query = " night "
        search.submit()
        #expect(search.isFinding)
        let deadline = ContinuousClock.now + .seconds(30)
        while search.isFinding && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }

        #expect(!search.isFinding)
        #expect(search.searchedQuery == "night")
        #expect(search.count == 40)
        let current = try #require(search.currentIndex)
        #expect(search.result(at: current)?.pageIndex == 25)
        #expect(revealed.map(\.pageIndex) == [25])
        #expect(search.highlights.current?.page == 25)
        #expect(search.highlights.ranges.count == 40)
        #expect(search.strings.count == 40)

        // Return again moves on, and wraps at the end.
        search.submit()
        #expect(search.result(at: try #require(search.currentIndex))?.pageIndex == 26)
        search.select(39)
        search.next()
        #expect(search.currentIndex == 0)
        search.previous()
        #expect(search.currentIndex == 39)

        _ = try await document.text(onPage: 25, lane: .interactive)
        #expect(document.textIfLoaded(onPage: 25) != nil)
        let version = search.highlights.version
        search.end()
        #expect(!search.isActive && search.query.isEmpty && search.count == 0)
        #expect(search.highlights.isEmpty && search.highlights.version > version)
        #expect(search.strings.count == 0)
        #expect(document.textIfLoaded(onPage: 25) == nil, "the document's text cache is trimmed too")
    }

    /// The status shows for a query typed with extra whitespace, and not once
    /// the field is edited away from what was searched.
    @MainActor
    @Test func queryIsCurrentAsNormalized() async throws {
        let search = DocumentSearch(document: try HayroDocument(data: Self.pages([["Wear goggles for night", "vision"]])))
        search.begin()
        search.query = "night  \tvision "
        search.submit()
        #expect(search.isQueryCurrent && search.isFinding)
        let deadline = ContinuousClock.now + .seconds(30)
        while search.isFinding && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(search.searchedQuery == "night vision" && search.count == 1)
        #expect(search.isQueryCurrent)
        search.query = "night visio"
        #expect(!search.isQueryCurrent)
    }

    /// Searching as typed: editing the query down to one letter drops the
    /// last query's matches, rather than leaving them to step through.
    @MainActor
    @Test func shorteningTheQueryBelowTwoLettersClearsTheMatches() async throws {
        let search = DocumentSearch(document: try HayroDocument(data: Self.pages([["a night out"], ["night"]])))
        search.begin()
        search.query = "night"
        search.searchAsTyped()
        let deadline = ContinuousClock.now + .seconds(30)
        while search.isFinding && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(search.count == 2 && !search.highlights.isEmpty)

        search.query = "n"
        search.searchAsTyped()
        #expect(search.count == 0 && search.currentIndex == nil)
        #expect(search.highlights.isEmpty)
        #expect(search.searchedQuery.isEmpty && !search.isFinding)
        search.next()
        #expect(search.currentIndex == nil, "nothing to step through")

        // Return still searches for it.
        search.submit()
        #expect(search.searchedQuery == "n" && search.isFinding)
        search.end()
    }

    /// A reader who goes elsewhere while the search runs (a link, a scroll)
    /// stays there: the first match is selected but not scrolled to.
    @MainActor
    @Test func aReaderWhoMovedOnIsNotPulledToTheFirstMatch() async throws {
        let document = try HayroDocument(data: Self.pages(Array(repeating: ["a night out"], count: 40)))
        for (moves, expected) in [(false, [5]), (true, [])] {
            let search = DocumentSearch(document: document)
            var revealed: [Int] = []
            var readerPage = 5
            search.reveal = { revealed.append($0.pageIndex) }
            search.startPage = { readerPage }
            search.begin()
            search.query = "night"
            search.submit()
            if moves { readerPage = 30 }   // before any match is in
            let deadline = ContinuousClock.now + .seconds(30)
            while search.isFinding && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }

            #expect(search.count == 40)
            let current = try #require(search.currentIndex, "a match is selected either way")
            #expect(search.result(at: current)?.pageIndex == 5)
            #expect(revealed == expected, "moved on: \(moves)")
            search.next()
            #expect(revealed.last == 6, "stepping shows the match")
            search.end()
        }
    }

    /// With no match after the reader's page, the search selects the first
    /// one when it ends: shown only if the reader is still where it started.
    @MainActor
    @Test func theFirstMatchWhenTheSearchEndsIsShownOnlyIfTheReaderStayed() async throws {
        let document = try HayroDocument(data: Self.pages([["a night out"], ["a day out"], ["a day in"]]))
        for (moves, expected) in [(false, [0]), (true, [])] {
            let search = DocumentSearch(document: document)
            var revealed: [Int] = []
            var readerPage = 2
            search.reveal = { revealed.append($0.pageIndex) }
            search.startPage = { readerPage }
            search.begin()
            search.query = "night"
            search.submit()
            if moves { readerPage = 1 }
            let deadline = ContinuousClock.now + .seconds(30)
            while search.isFinding && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(search.currentIndex == 0)
            #expect(revealed == expected, "moved on: \(moves)")
            search.end()
        }
    }

    /// A reader going away stops its search: no matches arrive afterwards,
    /// and the document isn't trimmed (it may be on its way out).
    @MainActor
    @Test func cancelStopsTheSearchWithoutTrimming() async throws {
        let document = try HayroDocument(data: Self.pages(Array(repeating: ["a night out"], count: 40)))
        let search = DocumentSearch(document: document)
        _ = try await document.text(onPage: 0, lane: .interactive)
        var revealed = 0
        search.reveal = { _ in revealed += 1 }
        search.begin()
        search.query = "night"
        search.submit()
        #expect(search.isFinding)
        search.cancel()
        #expect(!search.isFinding && search.searchedQuery.isEmpty)
        try await Task.sleep(for: .milliseconds(500))
        #expect(search.count == 0 && search.highlights.isEmpty && revealed == 0)
        #expect(document.textIfLoaded(onPage: 0) != nil, "not trimmed")
    }

    /// Ending a search that trimmed the document's text cache always changes
    /// the highlights (the view's cue to load its visible text again), even
    /// with no matches; ending one that never ran leaves the cache alone.
    @MainActor
    @Test func endCuesTheViewWhenItTrims() async throws {
        let document = try HayroDocument(data: Self.pages([["a night out"], ["a day out"]]))
        let search = DocumentSearch(document: document)
        _ = try await document.text(onPage: 0, lane: .interactive)

        search.begin()
        search.end()
        #expect(search.highlights.version == 0)
        #expect(document.textIfLoaded(onPage: 0) != nil, "nothing searched, nothing trimmed")

        search.begin()
        search.query = "zzzzqqq"
        search.submit()
        let deadline = ContinuousClock.now + .seconds(30)
        while search.isFinding && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(search.count == 0 && search.highlights.isEmpty)
        let version = search.highlights.version
        search.end()
        #expect(search.highlights.version > version)
        #expect(document.textIfLoaded(onPage: 0) == nil)
    }
}
