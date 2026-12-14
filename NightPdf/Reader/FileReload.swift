//
//  FileReload.swift
//  NightPdf
//

import Foundation

/// When a watched file changes, what to reload the reader with: the file
/// once the tool rewriting it has finished, opened.
///
/// The core opens what it can of a cut-off PDF, so a file read mid-write can
/// open, with blank pages and no outline. A file whose size or date is still
/// changing isn't read. One that doesn't end with the PDF end marker is
/// unfinished: it never replaces a document the reader shows, which stays
/// until the file changes again. A whole file with fewer pages than the
/// reader shows may still be growing, and is taken once it has stayed as it
/// is for `patience`; so is an unfinished one when the reader shows nothing.
///
/// Runs off the main actor, all of it: the read is coordinated, and the
/// coordinator first asks the file's presenters to save, among them the
/// reader's own document, which saves on the main thread.
nonisolated enum FileReload {
    static let patience: Duration = .seconds(2)

    /// A file's contents and the document they open as.
    struct Contents: Sendable {
        let data: Data
        let document: HayroDocument
    }

    /// The file's contents once settled, or nil if they don't open or are
    /// unfinished, the file is gone, or the task was cancelled. `pageCount`
    /// is the open document's, 0 when the reader shows none.
    @concurrent static func settledContents(of url: URL, pageCount: Int) async -> Contents? {
        var stamp = stamp(of: url)
        var stillSince = ContinuousClock.now
        var checked: Stamp?
        var openable: Contents?
        while !Task.isCancelled {
            try? await Task.sleep(for: FileWatcher.settleDelay)
            let now = Self.stamp(of: url)
            guard now == stamp else {
                stamp = now
                stillSince = .now
                continue
            }
            guard let stamp else { return nil }
            if checked != stamp {
                checked = stamp
                openable = nil
                if let data = await read(url), isWhole(data) || pageCount == 0,
                   let document = try? HayroDocument(data: data), document.pageCount > 0 {
                    let contents = Contents(data: data, document: document)
                    if isWhole(data) && document.pageCount >= pageCount { return contents }
                    openable = contents
                }
            }
            if ContinuousClock.now - stillSince >= patience { return openable }
        }
        return nil
    }

    private struct Stamp: Equatable {
        let date: Date
        let size: Int
    }

    private static func stamp(of url: URL) -> Stamp? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false)),
              let date = attributes[.modificationDate] as? Date, let size = attributes[.size] as? Int
        else { return nil }
        return Stamp(date: date, size: size)
    }

    private static let readQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "NightPdf.FileReload"
        return queue
    }()

    /// Reads the file as a coordinated reader, so a writer that coordinates
    /// (a sync client, another app) is done first. Doesn't wait on a thread
    /// for the file's presenters, and gives up when the task is cancelled.
    /// The bytes are copied, not mapped: a tool that cuts the file short in
    /// place would pull mapped pages out from under the reader.
    @concurrent private static func read(_ url: URL) async -> Data? {
        guard !Task.isCancelled else { return nil }
        // The coordinator's calls may come from any thread.
        nonisolated(unsafe) let coordinator = NSFileCoordinator(filePresenter: nil)
        let intent = NSFileAccessIntent.readingIntent(with: url)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                coordinator.coordinate(with: [intent], queue: readQueue) { error in
                    continuation.resume(returning: error == nil ? try? Data(contentsOf: intent.url) : nil)
                }
            }
        } onCancel: {
            coordinator.cancel()
        }
    }

    /// A PDF ends with `%%EOF`, which readers look for in the last 1 KB.
    static func isWhole(_ data: Data) -> Bool {
        data.suffix(1024).range(of: Data("%%EOF".utf8)) != nil
    }
}
