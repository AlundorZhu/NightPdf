//
//  ReaderView.swift
//  NightPdf
//

import os
import SwiftUI
internal import NightPdfCore

struct ReaderView: View {
    let data: Data
    let fileURL: URL?

    @State private var model: ReaderModel?
    /// Identifies the contents `model` was built from.
    @State private var loadedContents: ContentsFingerprint?
    /// Opening the contents DocumentGroup handed over, off the main actor.
    @State private var opening: Task<Void, Never>?

    var body: some View {
        Group {
            if let model {
                if let search = model.search {
                    DocumentReader(model: model, search: search)
                        // A new document starts with fresh views and closed sheets.
                        .id(ObjectIdentifier(model))
                } else {
                    ContentUnavailableView(
                        "Can’t Open PDF",
                        systemImage: "exclamationmark.triangle",
                        description: Text("The file may be damaged, password protected, or not a valid PDF.")
                    )
                }
            } else {
                Color.clear
            }
        }
        // DocumentGroup hands over new data when it hears of a change on disk
        // (iCloud, another app saving); reopen it at the same place.
        .onChange(of: ContentsFingerprint(data), initial: true) { _, _ in
            load(data)
        }
        // It doesn't hear of a file rewritten by a tool, like a LaTeX build,
        // so watch the file as well. The file is read and opened off the
        // main actor; closing the reader cancels it.
        .task(id: fileURL) {
            guard let fileURL else { return }
            for await _ in FileWatcher.changes(at: fileURL) {
                let pageCount = model?.document?.pageCount ?? 0
                guard let reload = await FileReload.settledContents(of: fileURL, pageCount: pageCount),
                      !Task.isCancelled else { continue }
                let contents = ContentsFingerprint(reload.data)
                guard contents != loadedContents else { continue }
                loadedContents = contents
                opening?.cancel()
                show(reload.document)
            }
        }
        // Renamed or moved while open.
        .onChange(of: fileURL) { _, url in
            model?.fileDidMove(to: url)
        }
        // Closed: SwiftUI may keep a closed window's views, which then hold
        // no reader. Shown again, the file opens again.
        .onAppear {
            load(data)
        }
        .onDisappear {
            opening?.cancel()
            opening = nil
            model?.close()
            model = nil
            loadedContents = nil
        }
    }

    /// Opens `data` off the main actor and shows it, unless it's what's
    /// already showing.
    private func load(_ data: Data) {
        let contents = ContentsFingerprint(data)
        guard contents != loadedContents else { return }
        loadedContents = contents
        opening?.cancel()
        opening = Task {
            let document = await Self.open(data)
            guard !Task.isCancelled else { return }
            show(document)
        }
    }

    /// The new reader opens where the old one was, at the same zoom.
    private func show(_ document: HayroDocument?) {
        model = model?.reopened(with: document, fileURL: fileURL) ?? ReaderModel(document: document, fileURL: fileURL)
    }

    /// Damaged, password-protected and empty files all open as nil.
    @concurrent private static func open(_ data: Data) async -> HayroDocument? {
        Signposts.signposter.withIntervalSignpost("Load Document") {
            try? HayroDocument(data: data)
        }
    }
}

/// A cheap stand-in for comparing file contents, which can be large: the size
/// and the bytes at each end. A PDF that's rewritten or appended to changes
/// at the end.
struct ContentsFingerprint: Equatable {
    let count: Int
    let head: Int
    let tail: Int

    init(_ data: Data) {
        let length = 8192
        count = data.count
        head = Self.hash(data.prefix(length))
        tail = Self.hash(data.suffix(length))
    }

    /// `Data`'s own hash only looks at its first few bytes.
    private static func hash(_ data: Data) -> Int {
        var hasher = Hasher()
        data.withUnsafeBytes { hasher.combine(bytes: $0) }
        return hasher.finalize()
    }
}

/// Back to where the last jump left from; a long press clears the history.
struct ReturnButton: View {
    let model: ReaderModel
    let destination: Destination

    var body: some View {
        Button {
            withAnimation { model.returnToPrevious() }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "arrow.uturn.backward")
                Text("\(destination.page + 1)")
                    .monospacedDigit()
            }
        }
        .accessibilityLabel("Back to page \(destination.page + 1)")
        .accessibilityIdentifier("reader.back")
        .contextMenu {
            Button("Clear History", systemImage: "xmark", role: .destructive) {
                withAnimation { model.clearReturnStack() }
            }
        }
    }
}

/// How the search for the text in the field stands: "3 of 120", under way, or nothing found.
struct SearchStatus: View {
    let search: DocumentSearch

    var body: some View {
        if search.isQueryCurrent && !search.searchedQuery.isEmpty {
            Group {
                if let status = search.statusText {
                    Text(status)
                } else if search.isFinding {
                    ProgressView()
                } else {
                    Text("No matches")
                }
            }
            .monospacedDigit()
            .accessibilityIdentifier("search.status")
        }
    }
}
