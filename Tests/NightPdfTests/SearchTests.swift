//
//  SearchTests.swift
//  NightPdfTests
//

import Foundation
import Testing
@testable import NightPdf
import NightPdfCore

/// The search engine over tracemonkey.pdf.
@Suite(.timeLimit(.minutes(1)))
struct SearchCapTests {
    /// The results list makes a match's snippet in the core.
    @MainActor
    @Test func snippetsAreMadeForResults() async throws {
        let search = DocumentSearch(document: try HayroDocument(data: TestPDF.fetched("tracemonkey")))
        search.isActive = true
        search.query = "tracemonkey"
        search.submit()
        let deadline = ContinuousClock.now + .seconds(30)
        while search.isFinding && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let first = try #require(search.search?.matchAt(index: 0))
        let snippet = try #require(await search.snippet(for: first))
        let bold = snippet.runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }
        #expect(bold.map { String(snippet[$0.range].characters).lowercased() } == ["tracemonkey"])
        search.end()
    }
}

/// The results list follows a search.
@MainActor
@Suite struct SearchResultsListTests {
    /// A list open during a scan takes in what the scan found a few
    /// times a second, not with every batch, and stays about `rowLimit` rows.
    @Test func aListTakesInAScanAFewTimesASecond() async throws {
        let line = Array(repeating: "night", count: 5).joined(separator: " ")
        let document = try HayroDocument(data: TestPDF.text(pages: Array(repeating: line, count: 1_200)))
        let search = DocumentSearch(document: document)
        search.startPage = { 799 }
        search.isActive = true
        search.query = "night"
        search.submit()
        let list = SearchResultsList(search: search)
        let start = ContinuousClock.now
        await list.follow()
        let elapsed = ContinuousClock.now - start
        #expect(!search.isFinding && search.count == 6_000)
        let listing = try #require(list.listing)
        #expect(listing.pages.contains { $0.page == 799 } && listing.hasEarlier && list.generation == 1)
        #expect(elapsed < .seconds(20))
        let first = try #require(listing.pages.first?.page)
        list.refresh(.earlier)
        #expect(try #require(list.listing?.pages.first?.page) < first && list.generation == 1)
        search.end()
    }
}
