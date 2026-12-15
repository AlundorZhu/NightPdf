//
//  DocumentSearchTests.swift
//  NightPdfTests
//

import Foundation
import Testing
@testable import NightPdf

/// The search's own state on generated pages.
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

    /// Waits for the search under way to finish.
    @MainActor
    private static func finish(_ search: DocumentSearch) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while search.isFinding && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!search.isFinding)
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
    /// leaves search open.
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
        #expect(search.isActive)
        search.end()
    }

    /// The first match selected is the first on or after the reader's page;
    /// ending the search drops its matches.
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

        // Return again moves on, and wraps at the end.
        search.submit()
        #expect(search.result(at: try #require(search.currentIndex))?.pageIndex == 26)
        search.select(39)
        search.next()
        #expect(search.currentIndex == 0)
        search.previous()
        #expect(search.currentIndex == 39)

        _ = try await document.text(onPage: 25)
        #expect(document.textIfLoaded(onPage: 25) != nil)
        let version = search.highlights.version
        search.end()
        #expect(!search.isActive && search.query.isEmpty && search.count == 0)
        #expect(search.highlights.isEmpty && search.highlights.version > version)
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
        _ = try await document.text(onPage: 0)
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
        _ = try await document.text(onPage: 0)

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
