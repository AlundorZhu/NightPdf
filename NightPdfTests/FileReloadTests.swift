//
//  FileReloadTests.swift
//  NightPdfTests
//

import Foundation
import Testing
@testable import NightPdf

/// Reloading a watched file only once the tool writing it has finished.
@Suite(.serialized, .timeLimit(.minutes(1)))
nonisolated struct FileReloadTests {
    private static func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "FileReloadTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Writes `data` over the file in place, the way a slow tool does.
    private static func overwrite(_ file: URL, with data: Data) throws {
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: data)
        try handle.close()
    }

    private static let finished = TestPDF.text(pages: (1...6).map { "Page \($0) of the new build" })

    /// Everything but the cross-reference table and the end marker: the
    /// core opens it, with every page.
    private static var unfinished: Data {
        let end = finished.range(of: Data("xref".utf8))!.lowerBound
        return finished.prefix(upTo: end)
    }

    /// A tool that stops for a moment before the end of the file: the
    /// reload waits for the end, and shows the finished file.
    @Test func aFileStillBeingWrittenIsReloadedOnlyOnceFinished() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "paper.pdf")
        try TestPDF.text("one", "two").write(to: file)
        try #require(HayroDocument.pageCount(of: Self.unfinished) == 6, "the core opens what it can of a cut-off file")
        #expect(!FileReload.isWhole(Self.unfinished) && FileReload.isWhole(Self.finished))

        try Self.overwrite(file, with: Self.unfinished)
        let reload = Task { await FileReload.settledContents(of: file, pageCount: 2) }
        try await Task.sleep(for: .seconds(1))
        try Self.overwrite(file, with: Self.finished)
        #expect(await reload.value == Self.finished)
    }

    /// Fewer pages than the reader shows, while the file still changes:
    /// the half written so far isn't shown.
    @Test func aFileWithFewerPagesWaitsWhileItChanges() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "paper.pdf")
        let early = TestPDF.text("one", "two")   // whole, but short
        try early.write(to: file)
        let reload = Task { await FileReload.settledContents(of: file, pageCount: 6) }
        try await Task.sleep(for: .seconds(1))
        try Self.overwrite(file, with: Self.finished)
        #expect(await reload.value == Self.finished)
    }

    /// A file that stays unfinished, or shorter, is what the tool wrote:
    /// it is shown once it has stayed that way for a while.
    @Test func aFileThatStaysAsItIsIsReloaded() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "paper.pdf")
        let shorter = TestPDF.text("one", "two")
        for (data, pageCount) in [(shorter, 6), (Self.unfinished, 6), (Self.finished, 2)] {
            try data.write(to: file)
            let start = ContinuousClock.now
            #expect(await FileReload.settledContents(of: file, pageCount: pageCount) == data)
            let waited = ContinuousClock.now - start
            if data == Self.finished {
                #expect(waited < FileReload.patience, "a finished file with more pages loads at once")
            } else {
                #expect(waited >= FileReload.patience)
            }
        }
    }

    /// A rewrite that doesn't open, and a file that went away, keep what's shown.
    @Test func aFileThatDoesNotOpenIsNotReloaded() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "paper.pdf")
        try Data("%PDF-1.4 not yet".utf8).write(to: file)
        #expect(await FileReload.settledContents(of: file, pageCount: 2) == nil)
        try FileManager.default.removeItem(at: file)
        #expect(await FileReload.settledContents(of: file, pageCount: 2) == nil)
    }
}
