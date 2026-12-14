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
/// after on request, about `rowLimit` rows at a time.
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

    /// The pages with matches as a scan from `firstPage` has found them
    /// after `steps` pages, in page order, as `DocumentSearch.resultsPages`
    /// gives them. `matches(page)` is the number of matches on a page.
    private static func found(steps: Int, of pageCount: Int, from firstPage: Int,
                              matches: (Int) -> Int) -> [DocumentSearch.ResultsPage] {
        var pages: [DocumentSearch.ResultsPage] = []
        var first = 0
        for step in 0..<steps {
            let page = (firstPage + step) % pageCount
            guard matches(page) > 0 else { continue }
            pages.append(DocumentSearch.ResultsPage(pageIndex: page, first: first, count: matches(page)))
            first += matches(page)
        }
        return pages.sorted { $0.pageIndex < $1.pageIndex }
    }

    /// QM3: the list opened while the scan runs, at any point of it, keeps
    /// the pages above the current match as they are while the rest of the
    /// scan comes in, wrapped pages included (they used to be pushed in above
    /// it), takes in later pages below it up to about `rowLimit` rows, and
    /// once the scan is over offers the earlier pages.
    @Test func aListOpenedDuringTheScanKeepsThePagesAboveTheCurrentMatch() throws {
        let pageCount = 2_000, firstPage = 1_000, chunk = 50
        let matches = { (page: Int) in page % 7 == 0 ? 0 : 1 + page % 3 }
        // The current match: the first (on the reader's page), and one on a
        // wrapped page, once found.
        for currentPage in [firstPage, 150] {
            for opened in stride(from: chunk, through: pageCount, by: chunk) {
                let atOpening = Self.found(steps: opened, of: pageCount, from: firstPage, matches: matches)
                guard let currentRun = atOpening.first(where: { $0.pageIndex == currentPage }) else { continue }
                let current = currentRun.first
                var window = try #require(SearchResultsList.window(around: current, in: atOpening, firstPage: firstPage,
                                                                   isFinding: opened < pageCount))
                var above: [Int]?
                for steps in stride(from: opened, through: pageCount, by: chunk) {
                    let isFinding = steps < pageCount
                    let all = Self.found(steps: steps, of: pageCount, from: firstPage, matches: matches)
                    let listed = SearchResultsList.listed(window, in: all, firstPage: firstPage, isFinding: isFinding)
                    window = listed.window
                    let pages = all[listed.range]
                    let shown = pages.map(\.pageIndex)
                    let place = try #require(shown.firstIndex(of: currentPage), "opened at \(opened), \(steps) searched")
                    let before = Array(shown[...place])
                    if above == nil { above = before }
                    #expect(before == above, "nothing comes in above the current match: opened at \(opened), \(steps) searched")
                    let rows = pages.reduce(0) { $0 + $1.count + 1 }
                    #expect(rows <= SearchResultsView.rowLimit + 2 * 4, "\(rows) rows: about the limit, give or take a page")
                    if !isFinding {
                        #expect(window.last != nil, "closed once the scan is over")
                        let hasEarlier = listed.range.lowerBound > listed.segment.lowerBound
                        #expect(hasEarlier == (shown.first != all.first?.pageIndex))
                    }
                }
            }
        }
    }

    /// A list opened once the scan is over has pages on both sides of the
    /// current match, about `rowLimit` rows; Show Earlier and Show Later add
    /// to it and keep what was listed.
    @Test func aListAfterTheScanGrowsBothWays() throws {
        let all = Self.found(steps: 2_000, of: 2_000, from: 1_000, matches: { _ in 50 })
        let current = try #require(all.first { $0.pageIndex == 500 }).first
        let window = try #require(SearchResultsList.window(around: current, in: all, firstPage: 1_000, isFinding: false))
        let listed = SearchResultsList.listed(window, in: all, firstPage: 1_000, isFinding: false)
        let shown = all[listed.range].map(\.pageIndex)
        #expect(shown.first! < 500 && shown.last! > 500 && shown == Array(shown.first!...shown.last!))
        #expect(shown.count <= SearchResultsView.rowLimit / 50 + 2)
        let earlier = SearchResultsView.extend(listed.range, in: all[listed.segment], before: true)
        #expect(earlier.lowerBound < listed.range.lowerBound && earlier.upperBound == listed.range.upperBound)
    }

    /// QM4: a list open during a scan takes in what the scan found a few
    /// times a second, not with every batch, and stays about `rowLimit` rows.
    @Test func aListTakesInAScanAFewTimesASecond() async throws {
        let line = Array(repeating: "night", count: 5).joined(separator: " ")
        let document = try HayroDocument(data: TestPDF.text(pages: Array(repeating: line, count: 1_200)))
        let search = DocumentSearch(document: document)
        search.startPage = { 799 }
        search.begin()
        search.query = "night"
        search.submit()
        let list = SearchResultsList(search: search)
        let start = ContinuousClock.now
        await list.follow()
        let elapsed = ContinuousClock.now - start
        #expect(!search.isFinding && search.count == 6_000)
        #expect(list.refreshes <= Int(elapsed / SearchResultsList.interval) + 2,
                "\(list.refreshes) looks at the search in \(elapsed) of scanning")
        let rows = list.pages.reduce(0) { $0 + $1.results.count + 1 }
        let most = list.pages.map(\.results.count).max() ?? 0
        #expect(rows > 0 && rows <= SearchResultsView.rowLimit + 2 * (most + 1),
                "\(rows) rows on pages \(list.pages.first?.pageIndex ?? -1)...\(list.pages.last?.pageIndex ?? -1)")
        #expect(list.pages.contains { $0.pageIndex == 799 })
        #expect(list.pages.flatMap(\.results).allSatisfy { search.result(at: $0.id) == $0 })

        let first = try #require(list.pages.first?.pageIndex)
        #expect(list.hasEarlier && list.showsEarlierRow)
        list.showEarlier()
        #expect(list.pages.first!.pageIndex < first && list.pages.contains { $0.pageIndex == first })
        search.end()
    }
}
