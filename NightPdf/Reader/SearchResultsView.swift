//
//  SearchResultsView.swift
//  NightPdf
//

import SwiftUI

/// The matches for the current search, grouped by page: the pages around
/// the current match, about `rowLimit` matches at a time, with buttons for
/// the pages before and after. (A list of every match of a common word in
/// a long document would take seconds to show.)
struct SearchResultsView: View {
    let search: DocumentSearch

    @Environment(\.dismiss) private var dismiss
    /// The pages listed, as positions in `search.resultsPages`; nil until shown.
    @State private var shown: Range<Int>?

    static let rowLimit = 1_000

    var body: some View {
        VStack(spacing: 0) {
            // A NavigationStack here would inherit DocumentGroup's back button.
            HStack {
                Text(title)
                    .font(.headline)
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
                let pages = search.resultsPages
                let shown = listed(in: pages)
                List {
                    if shown.lowerBound > 0 {
                        Button("Show Earlier Pages", systemImage: "chevron.up") {
                            self.shown = Self.extend(shown, in: pages, before: true)
                        }
                        .accessibilityIdentifier("results.earlier")
                    }
                    ForEach(pages[shown]) { page in
                        Section {
                            ForEach(page.first..<page.first + page.count, id: \.self) { index in
                                if let result = search.result(at: index) {
                                    ResultRow(search: search, result: result) { dismiss() }
                                        .listRowBackground(index == search.currentIndex
                                                           ? Color.accentColor.opacity(0.15) : nil)
                                        .id(index)
                                }
                            }
                        } header: {
                            Text("Page \(page.pageIndex + 1)")
                                .foregroundStyle(.primary)
                                .accessibilityIdentifier("results.page.\(page.pageIndex + 1)")
                        }
                        .headerProminence(.increased)
                    }
                    if shown.upperBound < pages.count {
                        Button("Show Later Pages", systemImage: "chevron.down") {
                            self.shown = Self.extend(shown, in: pages, before: false)
                        }
                        .accessibilityIdentifier("results.later")
                    }
                }
                .listStyle(.plain)
                .onAppear {
                    if let current = search.currentIndex {
                        proxy.scrollTo(current, anchor: .center)
                    }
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

    /// The pages to list: those chosen with the buttons, or to start with,
    /// pages around the current match's.
    private func listed(in pages: [DocumentSearch.ResultsPage]) -> Range<Int> {
        guard let shown else {
            let current = search.currentIndex ?? 0
            let at = pages.firstIndex { $0.first <= current && current < $0.first + $0.count } ?? 0
            return Self.extend(at..<min(at + 1, pages.count), in: pages, before: nil)
        }
        let upper = min(shown.upperBound, pages.count)
        return min(shown.lowerBound, upper)..<upper
    }

    /// `range` with about `rowLimit` more matches' pages before it, after it,
    /// or (nil) on both sides.
    static func extend(_ range: Range<Int>, in pages: [DocumentSearch.ResultsPage], before: Bool?) -> Range<Int> {
        var lower = range.lowerBound, upper = range.upperBound
        var rows = 0
        var goesBack = true
        while rows < rowLimit {
            let canGoBack = before != false && lower > 0
            let canGoOn = before != true && upper < pages.count
            goesBack.toggle()
            if canGoBack && (!canGoOn || goesBack) {
                lower -= 1
                rows += pages[lower].count
            } else if canGoOn {
                rows += pages[upper].count
                upper += 1
            } else {
                break
            }
        }
        return lower..<upper
    }

    private var title: String {
        let matches = search.count == 1 ? "1 match" : "\(search.countText) matches"
        return search.isFinding ? "\(matches) so far" : matches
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
