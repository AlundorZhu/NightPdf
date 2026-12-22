//
//  SearchResultsView.swift
//  NightPdf
//

import SwiftUI
internal import NightPdfCore

extension ResultsPage: @retroactive Identifiable {
    /// Not a number, which would be taken for a match's row when scrolling.
    var id: String { "page \(page)" }
}

/// The matches for the current search, grouped by page: the pages around
/// the current match (`Search.listing`), with buttons for the pages before and
/// after.
struct SearchResultsView: View {
    let search: DocumentSearch

    @Environment(\.dismiss) private var dismiss
    @State private var list: SearchResultsList
    /// The match to keep at the top after earlier pages were added above it.
    @State private var keptRow: Int?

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
                    if list.listing?.window.offersEarlier == true {
                        Button("Show Earlier Pages", systemImage: "chevron.up") {
                            let first = list.listing?.pages.first?.matches.first?.id
                            list.refresh(.earlier)
                            keptRow = first
                        }
                        .disabled(list.listing?.hasEarlier != true)
                        .accessibilityIdentifier("results.earlier")
                    }
                    ForEach(list.listing?.pages ?? []) { page in
                        Section {
                            ForEach(page.matches) { match in
                                ResultRow(search: search, match: match) { dismiss() }
                                    .listRowBackground(match.id == search.currentIndex
                                                       ? Color.accentColor.opacity(0.15) : nil)
                                    .id(match.id)
                            }
                        } header: {
                            Text("Page \(page.page + 1)")
                                .foregroundStyle(.primary)
                                .accessibilityIdentifier("results.page.\(page.page + 1)")
                        }
                        .headerProminence(.increased)
                    }
                    if list.listing?.hasLater == true {
                        Button("Show Later Pages", systemImage: "chevron.down") {
                            list.refresh(.later)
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

/// What the results list shows, taken from the search when the list opens or the
/// query changes, and every `interval` while the search runs (not with each
/// batch of matches: a list of a thousand rows is slow to compare).
@MainActor @Observable
final class SearchResultsList {
    /// What the list follows, so it looks again when either changes.
    struct Progress: Equatable {
        let query: String
        let isFinding: Bool
    }

    private(set) var listing: ResultsListing?
    /// Changes each time the list is made for a query.
    private(set) var generation = 0

    static let interval: Duration = .milliseconds(500)

    @ObservationIgnored private let search: DocumentSearch
    @ObservationIgnored private var query: String?

    init(search: DocumentSearch) {
        self.search = search
    }

    /// Takes in the search's results now, then every `interval` while it runs;
    /// ends with the results as they stand when it's over.
    func follow() async {
        refresh()
        while search.isFinding && !Task.isCancelled {
            try? await Task.sleep(for: Self.interval)
            refresh()
        }
    }

    func refresh(_ growth: Growth? = nil) {
        let isNew = listing == nil || query != search.searchedQuery
        let listing = search.currentIndex.flatMap {
            search.search?.listing(window: isNew ? nil : listing?.window, current: $0, growth: growth)
        }
        if listing != self.listing { self.listing = listing }
        guard isNew, listing != nil else { return }
        query = search.searchedQuery
        generation += 1
    }
}

/// A match with the text around it, made when the row shows.
private struct ResultRow: View {
    let search: DocumentSearch
    let match: SearchMatch
    let chosen: () -> Void

    @State private var snippet: AttributedString?

    var body: some View {
        Button {
            search.select(match.id)
            chosen()
        } label: {
            Text(snippet ?? "")
                .font(.subheadline)
                .foregroundStyle(.primary)
                .lineLimit(2, reservesSpace: true)
        }
        .accessibilityIdentifier("results.row.\(match.id)")
        .task(id: match) {
            snippet = await search.snippet(for: match)
        }
    }
}
