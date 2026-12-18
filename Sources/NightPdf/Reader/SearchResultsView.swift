//
//  SearchResultsView.swift
//  NightPdf
//

import SwiftUI

/// The matches for the current search, grouped by page: the pages around
/// the current match, about `rowLimit` rows (matches and page headers) at a
/// time, with buttons for the pages before and after. (A list of every match
/// of a common word in a long document would take seconds to show, and on
/// the Mac a list of a thousand pages takes most of a second to update.)
struct SearchResultsView: View {
    let search: DocumentSearch

    @Environment(\.dismiss) private var dismiss
    @State private var list: SearchResultsList
    /// The match to keep at the top after earlier pages were added above it.
    @State private var keptRow: Int?

    static let rowLimit = 500

    init(search: DocumentSearch) {
        self.search = search
        _list = State(initialValue: SearchResultsList(search: search))
    }

    var body: some View {
        VStack(spacing: 0) {
            // A NavigationStack here would inherit DocumentGroup's back button.
            HStack {
                ResultsTitle(search: search)
                Spacer()
                Button("Done", systemImage: "xmark", role: .close) { dismiss() }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .labelStyle(.iconOnly)
                    .controlSize(.large)
                    .accessibilityIdentifier("results.done")
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)
            .padding(.bottom, 8)

            ScrollViewReader { proxy in
                List {
                    if list.showsEarlierRow {
                        Button("Show Earlier Pages", systemImage: "chevron.up") {
                            let first = list.pages.first?.results.first?.id
                            list.showEarlier()
                            keptRow = first
                        }
                        .disabled(!list.hasEarlier)
                        .accessibilityIdentifier("results.earlier")
                    }
                    ForEach(list.pages) { page in
                        Section {
                            ForEach(page.results) { result in
                                ResultRow(search: search, result: result) { dismiss() }
                                    .listRowBackground(result.id == search.currentIndex
                                                       ? Color.accentColor.opacity(0.15) : nil)
                                    .id(result.id)
                            }
                        } header: {
                            Text("Page \(page.pageIndex + 1)")
                                .foregroundStyle(.primary)
                                .accessibilityIdentifier("results.page.\(page.pageIndex + 1)")
                        }
                        .headerProminence(.increased)
                    }
                    if list.hasLater {
                        Button("Show Later Pages", systemImage: "chevron.down") {
                            list.showLater()
                        }
                        .accessibilityIdentifier("results.later")
                    }
                }
                .listStyle(.plain)
                .task(id: SearchResultsList.Progress(query: search.searchedQuery, isFinding: search.isFinding)) {
                    await list.follow()
                }
                // A new list: open it at the current match.
                .onChange(of: list.generation) {
                    if let current = search.currentIndex {
                        proxy.scrollTo(current, anchor: .center)
                    }
                }
                // Pages added above: back to where the reader was.
                .onChange(of: keptRow) {
                    guard let keptRow else { return }
                    proxy.scrollTo(keptRow, anchor: .top)
                    self.keptRow = nil
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .presentationDetents([.medium, .large])
        #if os(iOS)
        // Solid at half height too: on the glass, over the page, the
        // snippets lose their contrast.
        .presentationBackground(Color(.systemBackground))
        #else
        .frame(minWidth: 420, idealWidth: 480, minHeight: 400, idealHeight: 560)
        #endif
    }

    /// `range` with about `rowLimit` more rows' pages before it, after it,
    /// or (nil) on both sides, within `pages`. A page's header is a row too.
    static func extend<Pages: RandomAccessCollection<DocumentSearch.ResultsPage>>(
        _ range: Range<Int>, in pages: Pages, before: Bool?
    ) -> Range<Int> where Pages.Index == Int {
        var lower = range.lowerBound, upper = range.upperBound
        var rows = 0
        var goesBack = true
        while rows < rowLimit {
            let canGoBack = before != false && lower > pages.startIndex
            let canGoOn = before != true && upper < pages.endIndex
            goesBack.toggle()
            if canGoBack && (!canGoOn || goesBack) {
                lower -= 1
                rows += pages[lower].count + 1
            } else if canGoOn {
                rows += pages[upper].count + 1
                upper += 1
            } else {
                break
            }
        }
        return lower..<upper
    }
}

/// The count, which changes with every batch a scan finds: on its own, so
/// that the list isn't redrawn with it.
private struct ResultsTitle: View {
    let search: DocumentSearch

    var body: some View {
        let matches = search.count == 1 ? "1 match" : "\(search.countText) matches"
        Text(search.isFinding ? "\(matches) so far" : matches)
            .font(.headline)
    }
}

/// What the results list shows: a window of pages around the current
/// match, by page number, taken from the search when the list opens or the
/// query changes, and every `interval` while the scan runs (not with each
/// batch of matches: a list of a thousand rows is slow to compare).
///
/// While the scan runs, pages arrive in two places: after the last page
/// searched from the reader's page on, and, once it wraps round, after the
/// last one searched from the first page. Pages arrive above the current
/// match only at that wrap, so until the scan is over the window stays on
/// the current match's side of it: the pages above the reader's place stay
/// as they are, and new ones join at the bottom, until the window is full.
@MainActor @Observable
final class SearchResultsList {
    /// A listed page and its matches.
    struct Page: Identifiable, Equatable {
        let pageIndex: Int
        let results: [SearchResult]
        /// Not an Int, which would be taken for a match's row when scrolling.
        var id: String { "page \(pageIndex)" }
    }

    /// The pages listed, by page number: the first, and the last, nil while
    /// the window takes in pages as the scan finds them.
    struct Window: Equatable {
        var first: Int
        var last: Int?
    }

    /// What the list follows, so it looks again when either changes.
    struct Progress: Equatable {
        let query: String
        let isFinding: Bool
    }

    private(set) var pages: [Page] = []
    /// There are pages before the first listed to show now.
    private(set) var hasEarlier = false
    private(set) var hasLater = false
    /// The "Show Earlier Pages" row, decided with the window so that it
    /// doesn't come or go above the reader's place: it stays, disabled,
    /// while earlier pages may yet be found.
    private(set) var showsEarlierRow = false
    /// Changes each time the window is made for a query.
    private(set) var generation = 0
    /// How many times the list looked at the search (for tests).
    @ObservationIgnored private(set) var refreshes = 0

    /// While the scan runs, how often the list takes in what it found.
    static let interval: Duration = .milliseconds(500)

    @ObservationIgnored private let search: DocumentSearch
    @ObservationIgnored private var window: Window?
    /// The query the window was made for.
    @ObservationIgnored private var windowQuery: String?

    init(search: DocumentSearch) {
        self.search = search
    }

    /// Takes in the search's results now, then every `interval` while the
    /// scan runs; ends with the results as they stand when it's over.
    func follow() async {
        refresh()
        while search.isFinding && !Task.isCancelled {
            try? await Task.sleep(for: Self.interval)
            refresh()
        }
    }

    func refresh() {
        refreshes += 1
        let all = search.resultsPages
        if windowQuery != search.searchedQuery || window == nil {
            window = nil
            guard let current = search.currentIndex,
                  let window = Self.window(around: current, in: all, firstPage: search.firstPage,
                                           isFinding: search.isFinding)
            else {
                show(all, 0..<0, hasEarlier: false, hasLater: false)
                showsEarlierRow = false
                return
            }
            self.window = window
            windowQuery = search.searchedQuery
            show(all, window: window)
            showsEarlierRow = hasEarlier || (search.isFinding && window.first > 0)
            generation += 1
        } else if let window {
            show(all, window: window)
        }
    }

    func showEarlier() {
        guard var window else { return }
        let all = search.resultsPages
        let listed = Self.listed(window, in: all, firstPage: search.firstPage, isFinding: search.isFinding)
        let range = SearchResultsView.extend(listed.range, in: all[listed.segment], before: true)
        guard range.lowerBound < listed.range.lowerBound else { return }
        window.first = all[range.lowerBound].pageIndex
        show(all, window: window)
        showsEarlierRow = hasEarlier || (search.isFinding && window.first > 0)
    }

    func showLater() {
        guard var window, window.last != nil else { return }
        let all = search.resultsPages
        let listed = Self.listed(window, in: all, firstPage: search.firstPage, isFinding: search.isFinding)
        let range = SearchResultsView.extend(listed.range, in: all[listed.segment], before: false)
        guard range.upperBound > listed.range.upperBound else { return }
        window.last = all[range.upperBound - 1].pageIndex
        show(all, window: window)
    }

    private func show(_ all: [DocumentSearch.ResultsPage], window: Window) {
        let listed = Self.listed(window, in: all, firstPage: search.firstPage, isFinding: search.isFinding)
        self.window = listed.window
        show(all, listed.range, hasEarlier: listed.range.lowerBound > listed.segment.lowerBound,
             hasLater: listed.window.last != nil && listed.range.upperBound < listed.segment.upperBound)
    }

    private func show(_ all: [DocumentSearch.ResultsPage], _ range: Range<Int>, hasEarlier: Bool, hasLater: Bool) {
        let pages = all[range].map { page in
            let ranges = search.highlights.ranges[page.pageIndex] ?? []
            return Page(pageIndex: page.pageIndex, results: ranges.prefix(page.count).enumerated().map {
                SearchResult(id: page.first + $0.offset, pageIndex: page.pageIndex, range: $0.element)
            })
        }
        if pages != self.pages { self.pages = pages }
        if hasEarlier != self.hasEarlier { self.hasEarlier = hasEarlier }
        if hasLater != self.hasLater { self.hasLater = hasLater }
    }

    // MARK: - The window

    /// The positions in `all` (the pages with matches so far, in page order)
    /// that a window around `page` may cover: all of them once the scan is
    /// over, before then those on `page`'s side of the pages not searched yet.
    static func segment(around page: Int, in all: [DocumentSearch.ResultsPage], firstPage: Int,
                                    isFinding: Bool) -> Range<Int> {
        guard isFinding else { return all.indices }
        let wrap = all.firstIndex { $0.pageIndex >= firstPage } ?? all.endIndex
        return page >= firstPage ? wrap..<all.endIndex : all.startIndex..<wrap
    }

    /// About `rowLimit` rows' pages around match `current`.
    static func window(around current: Int, in all: [DocumentSearch.ResultsPage], firstPage: Int,
                                   isFinding: Bool) -> Window? {
        guard let at = all.firstIndex(where: { $0.first <= current && current < $0.first + $0.count }) else { return nil }
        let segment = segment(around: all[at].pageIndex, in: all, firstPage: firstPage, isFinding: isFinding)
        let range = SearchResultsView.extend(at..<at + 1, in: all[segment], before: nil)
        let open = isFinding && range.upperBound == segment.upperBound
        return Window(first: all[range.lowerBound].pageIndex, last: open ? nil : all[range.upperBound - 1].pageIndex)
    }

    /// The positions in `all` that `window` lists, the segment they are in,
    /// and the window, which stops taking in pages once it has `rowLimit` rows
    /// or the scan is over.
    static func listed(_ window: Window, in all: [DocumentSearch.ResultsPage], firstPage: Int,
                                   isFinding: Bool) -> (range: Range<Int>, segment: Range<Int>, window: Window) {
        let segment = segment(around: window.first, in: all, firstPage: firstPage, isFinding: isFinding)
        let lower = all[segment].firstIndex { $0.pageIndex >= window.first } ?? segment.upperBound
        var upper = lower
        var window = window
        if let last = window.last {
            upper = all[lower..<segment.upperBound].firstIndex { $0.pageIndex > last } ?? segment.upperBound
        } else {
            var rows = 0
            while upper < segment.upperBound && rows < SearchResultsView.rowLimit {
                rows += all[upper].count + 1
                upper += 1
            }
            if upper > lower && (upper < segment.upperBound || !isFinding) {
                window.last = all[upper - 1].pageIndex
            }
        }
        return (lower..<upper, segment, window)
    }
}

/// A match with the text around it, made when the row shows.
private struct ResultRow: View {
    let search: DocumentSearch
    let result: SearchResult
    let chosen: () -> Void

    @State private var snippet: AttributedString?

    var body: some View {
        Button {
            search.select(result.id)
            chosen()
        } label: {
            Text(snippet ?? "")
                .font(.subheadline)
                .foregroundStyle(.primary)
                .lineLimit(2, reservesSpace: true)
        }
        .accessibilityIdentifier("results.row.\(result.id)")
        .task(id: result) {
            snippet = await search.snippet(for: result)
        }
    }
}
