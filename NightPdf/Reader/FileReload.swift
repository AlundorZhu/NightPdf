//
//  FileReload.swift
//  NightPdf
//

import Foundation

/// When a watched file changes, what to reload the reader with: the file
/// once the tool rewriting it has finished.
///
/// The core opens what it can of a cut-off PDF, so a file read mid-write can
/// open, with blank pages and no outline. A file whose size or date is still
/// changing isn't read; one that doesn't end with the PDF end marker, or
/// that has fewer pages than the reader shows, is taken for unfinished and
/// read again when it changes. If it then stays as it is for `patience`,
/// it is what the tool wrote, and it is taken if it opens.
nonisolated enum FileReload {
    static let patience: Duration = .seconds(2)

    /// The file's contents once settled, or nil if they don't open, the file
    /// is gone, or the task was cancelled. `pageCount` is the open
    /// document's.
    static func settledContents(of url: URL, pageCount: Int) async -> Data? {
        var stamp = stamp(of: url)
        var stillSince = ContinuousClock.now
        var checked: Stamp?
        var openable: Data?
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
                if let data = read(url), let pages = HayroDocument.pageCount(of: data) {
                    if pages >= pageCount && isWhole(data) { return data }
                    openable = data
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

    private static func read(_ url: URL) -> Data? {
        var data: Data?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: nil) { url in
            data = try? Data(contentsOf: url, options: .mappedIfSafe)
        }
        return data
    }

    /// A PDF ends with `%%EOF`, which readers look for in the last 1 KB.
    static func isWhole(_ data: Data) -> Bool {
        data.suffix(1024).range(of: Data("%%EOF".utf8)) != nil
    }
}
