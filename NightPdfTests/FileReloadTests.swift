//
//  FileReloadTests.swift
//  NightPdfTests
//

import Foundation
import os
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

    /// Polls `condition` for up to `seconds`.
    private static func wait(seconds: Int, for condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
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
        let contents = await reload.value
        #expect(contents?.data == Self.finished)
        #expect(contents?.document.pageCount == 6, "opened")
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
        #expect(await reload.value?.data == Self.finished)
    }

    /// A whole file that stays shorter is what the tool wrote, and an
    /// unfinished one is all there is when the reader shows nothing: each
    /// is shown once it has stayed as it is for a while.
    @Test func aFileThatStaysAsItIsIsReloaded() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "paper.pdf")
        let shorter = TestPDF.text("one", "two")
        for (data, pageCount) in [(shorter, 6), (Self.unfinished, 0), (Self.finished, 2)] {
            try data.write(to: file)
            let start = ContinuousClock.now
            #expect(await FileReload.settledContents(of: file, pageCount: pageCount)?.data == data)
            let waited = ContinuousClock.now - start
            if data == Self.finished {
                #expect(waited < FileReload.patience, "a finished file with more pages loads at once")
            } else {
                #expect(waited >= FileReload.patience)
            }
        }
    }

    /// A file left unfinished, however long it stands still, never replaces
    /// the document the reader shows (QM2: it was taken after `patience`,
    /// its later pages blank and its outline gone).
    @Test func anUnfinishedFileNeverReplacesTheShownDocument() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "paper.pdf")
        try Self.unfinished.write(to: file)
        let start = ContinuousClock.now
        #expect(await FileReload.settledContents(of: file, pageCount: 6) == nil)
        #expect(ContinuousClock.now - start >= FileReload.patience, "it waited for the rest")
        #expect(await FileReload.settledContents(of: file, pageCount: 2) == nil, "nor one with fewer pages")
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

    // MARK: - The main thread

    /// Stands in for the reader's own document (DocumentGroup's), which a
    /// coordinated read asks to save first, and which saves on the main
    /// thread. With `holds`, it doesn't answer until `release()`.
    private nonisolated final class Presenter: NSObject, NSFilePresenter, @unchecked Sendable {
        let presentedItemURL: URL?
        let presentedItemOperationQueue = OperationQueue()
        private let holds: Bool
        private let state = OSAllocatedUnfairLock<(asked: Int, mainWasBusy: Bool, held: (@Sendable () -> Void)?)>(
            uncheckedState: (0, false, nil))

        init(url: URL, holds: Bool = false) {
            presentedItemURL = url
            self.holds = holds
        }

        var asked: Int { state.withLockUnchecked { $0.asked } }
        var mainWasBusy: Bool { state.withLockUnchecked { $0.mainWasBusy } }

        func savePresentedItemChanges(completionHandler: @escaping @Sendable ((any Error)?) -> Void) {
            if holds {
                state.withLockUnchecked { state in
                    state.asked += 1
                    state.held = { completionHandler(nil) }
                }
                return
            }
            // As the document does: the main thread saves. If the main
            // thread is the one waiting for this, it never gets to; give up
            // after a long while, so that the test fails rather than hangs.
            let saved = DispatchSemaphore(value: 0)
            DispatchQueue.main.async { saved.signal() }
            let busy = saved.wait(timeout: .now() + 30) == .timedOut
            state.withLockUnchecked { state in
                state.asked += 1
                state.mainWasBusy = state.mainWasBusy || busy
            }
            completionHandler(nil)
        }

        func release() {
            let held = state.withLockUnchecked { state in
                defer { state.held = nil }
                return state.held
            }
            held?()
        }
    }

    /// Q2-IPH-1: a reload started from the main actor, as the reader's is,
    /// reads the file off it. Its coordinated read waits for the file's
    /// presenters to save, and the reader's document saves on the main
    /// thread: a read on the main thread waited for itself, for good.
    @MainActor
    @Test func theReloadReadsTheFileOffTheMainThread() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "paper.pdf")
        try Self.finished.write(to: file)
        let presenter = Presenter(url: file)
        NSFileCoordinator.addFilePresenter(presenter)
        defer { NSFileCoordinator.removeFilePresenter(presenter) }

        let contents = await FileReload.settledContents(of: file, pageCount: 2)
        #expect(contents?.data == Self.finished)
        #expect(presenter.asked > 0, "the read was coordinated")
        #expect(!presenter.mainWasBusy, "the main thread was free to save while the file was read")
    }

    /// A reload stops when its task is cancelled (the reader closed), also
    /// while its read waits for a presenter that doesn't answer.
    @Test func aReloadStopsWhenCancelled() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "paper.pdf")
        try Self.finished.write(to: file)
        let presenter = Presenter(url: file, holds: true)
        NSFileCoordinator.addFilePresenter(presenter)
        defer { NSFileCoordinator.removeFilePresenter(presenter) }

        let done = OSAllocatedUnfairLock(initialState: false)
        let reload = Task {
            let contents = await FileReload.settledContents(of: file, pageCount: 2)
            done.withLock { $0 = true }
            return contents
        }
        try await Self.wait(seconds: 30) { presenter.asked > 0 }
        try #require(presenter.asked > 0, "the read waits for the presenter")
        reload.cancel()
        try await Self.wait(seconds: 30) { done.withLock { $0 } }
        let stopped = done.withLock { $0 }
        presenter.release()
        #expect(stopped, "cancelled while the read waited")
        #expect(await reload.value == nil)
    }
}
