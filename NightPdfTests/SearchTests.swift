//
//  SearchTests.swift
//  NightPdfTests
//

import Foundation
import Testing
@testable import NightPdf

nonisolated struct SearchSnippetTests {
    private func snippet(_ text: String, _ match: String, occurrence: Int = 0) -> SearchSnippet {
        let string = text as NSString
        var range = string.range(of: match)
        for _ in 0..<occurrence {
            let from = NSMaxRange(range)
            range = string.range(of: match, range: NSRange(location: from, length: string.length - from))
        }
        return SearchSnippet(range: range, in: string)
    }

    @Test func shortTextIsWhole() {
        let parts = snippet("Hello brave world  ", "brave")
        #expect(parts.head == "Hello ")
        #expect(parts.match == "brave")
        #expect(parts.tail == " world", "trailing space at the end of the page is dropped")
    }

    @Test func cutsAtWordsInLongText() {
        let text = (0..<60).map { "word\($0)" }.joined(separator: " ")
        let parts = snippet(text, "word30")
        #expect(parts.match == "word30")
        #expect(parts.head.hasPrefix("…word"), "the partial word at the start is dropped")
        #expect(parts.head.hasSuffix(" "))
        #expect(text.contains(parts.head.dropFirst()))
        #expect(parts.tail.hasPrefix(" word31"))
        #expect(parts.tail.hasSuffix(" …") == false && parts.tail.hasSuffix("…"))
        #expect(text.contains(parts.tail.dropLast()), "the partial word at the end is dropped")
    }

    @Test func collapsesWhitespace() {
        let parts = snippet("one\n\n  two\tthree", "two")
        #expect(parts.head == "one ")
        #expect(parts.tail == " three")
    }

    @Test func boldsTheMatchedOccurrence() {
        let parts = snippet("cat dog cat", "cat", occurrence: 1)
        #expect(parts.head == "cat dog ")
        #expect(parts.match == "cat")
        #expect(parts.tail == "")
    }

    @Test func rangePastTheTextIsEmpty() {
        let parts = SearchSnippet(range: NSRange(location: 5, length: 10), in: "short")
        #expect(parts == SearchSnippet(range: NSRange(location: 0, length: 0), in: ""))
        #expect(parts.match.isEmpty)
    }
}

/// The search engine over the bundled sample.
@Suite(.timeLimit(.minutes(1)))
nonisolated struct SearchCapTests {
    private func search(_ query: String, limit: Int) async throws -> (results: [SearchResult], isCapped: Bool) {
        let document = try HayroDocument(data: TestPDF.sample())
        var results: [SearchResult] = []
        var isCapped = false
        for await batch in DocumentSearch.matches(of: query, in: document, strings: PageStrings(), limit: limit) {
            for page in batch.pages {
                results += page.ranges.map { SearchResult(id: results.count, pageIndex: page.pageIndex, range: $0) }
            }
            isCapped = isCapped || batch.isCapped
        }
        return (results, isCapped)
    }

    @Test func stopsAtTheLimitInPageOrder() async throws {
        let all = try await search("e", limit: DocumentSearch.maxResults)
        #expect(!all.isCapped)
        try #require(all.results.count > 100, "the sample has plenty of e's")
        #expect(Set(all.results.map(\.pageIndex)).count > 1)

        let capped = try await search("e", limit: 100)
        #expect(capped.isCapped)
        #expect(capped.results.count == 100)
        let key = { (result: SearchResult) in [result.pageIndex, result.range.location] }
        #expect(capped.results.map(key) == all.results.prefix(100).map(key), "the first matches, in page order")
        #expect(all.results.map(key) == all.results.map(key).sorted { $0.lexicographicallyPrecedes($1) })
    }

    @Test func exactlyTheLimitIsNotCapped() async throws {
        let all = try await search("e", limit: DocumentSearch.maxResults)
        let exact = try await search("e", limit: all.results.count)
        #expect(exact.results.count == all.results.count)
        #expect(!exact.isCapped)
    }

    /// The results list makes a match's snippet from the page's text.
    @MainActor
    @Test func snippetsAreMadeForResults() async throws {
        let search = DocumentSearch(document: try HayroDocument(data: TestPDF.sample()))
        search.begin()
        search.query = "conclusion"
        search.submit()
        let deadline = ContinuousClock.now + .seconds(30)
        while search.isFinding && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let first = try #require(search.result(at: 0))
        let snippet = try #require(await search.snippet(for: first))
        let bold = snippet.runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }
        #expect(bold.map { String(snippet[$0.range].characters).lowercased() } == ["conclusion"])
        search.strings.trim()
        #expect(await search.snippet(for: first) == snippet, "read again once search let go of the text")
        search.end()
    }
}

/// The results list's pages: around the current match, and more before or
/// after on request, about `rowLimit` matches at a time.
@MainActor
@Suite struct SearchResultsListTests {
    @Test func listsPagesAroundTheCurrentMatch() {
        let pages = (0..<100).map { DocumentSearch.ResultsPage(pageIndex: $0, first: $0 * 50, count: 50) }
        let around = SearchResultsView.extend(50..<51, in: pages, before: nil)
        #expect(around.contains(50) && around.lowerBound > 0 && around.upperBound < pages.count)
        #expect(around.count <= SearchResultsView.rowLimit / 50 + 2)
        #expect(abs((50 - around.lowerBound) - (around.upperBound - 51)) <= 1, "as many pages on either side")
        let earlier = SearchResultsView.extend(around, in: pages, before: true)
        #expect(earlier.upperBound == around.upperBound && earlier.lowerBound < around.lowerBound)
        let later = SearchResultsView.extend(around, in: pages, before: false)
        #expect(later.lowerBound == around.lowerBound && later.upperBound > around.upperBound)
        #expect(SearchResultsView.extend(0..<1, in: Array(pages.prefix(3)), before: nil) == 0..<3, "a short list is whole")
    }
}
