//
//  FileReloadTests.swift
//  NightPdfTests
//

import Foundation
import os
import Testing
@testable import NightPdf

/// Reloading a watched file only once the tool writing it has finished.
@Suite(.timeLimit(.minutes(1)))
nonisolated struct FileReloadTests {
    private static func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "FileReloadTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static let finished = TestPDF.text(pages: (1...6).map { "Page \($0) of the new build" })

    /// Everything but the cross-reference table and the end marker: the
    /// core opens it, with every page.
    private static var unfinished: Data {
        let end = finished.range(of: Data("xref".utf8))!.lowerBound
        return finished.prefix(upTo: end)
    }

    /// A file left unfinished, however long it stands still, never replaces
    /// the document the reader shows (it used to be taken after `patience`,
    /// its later pages blank and its outline gone).
    @Test func anUnfinishedFileNeverReplacesTheShownDocument() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "paper.pdf")
        try Self.unfinished.write(to: file)
        let start = ContinuousClock.now
        #expect(await FileReload.settledContents(of: file, pageCount: 6) == nil)
        #expect(ContinuousClock.now - start >= FileReload.patience, "it waited for the rest")
    }

    // MARK: - The main thread

    /// Stands in for the reader's own document (DocumentGroup's), which a
    /// coordinated read asks to save first, and which saves on the main
    /// thread.
    private nonisolated final class Presenter: NSObject, NSFilePresenter, @unchecked Sendable {
        let presentedItemURL: URL?
        let presentedItemOperationQueue = OperationQueue()
        private let state = OSAllocatedUnfairLock<(asked: Int, mainWasBusy: Bool)>(uncheckedState: (0, false))

        init(url: URL) {
            presentedItemURL = url
        }

        var asked: Int { state.withLockUnchecked { $0.asked } }
        var mainWasBusy: Bool { state.withLockUnchecked { $0.mainWasBusy } }

        func savePresentedItemChanges(completionHandler: @escaping @Sendable ((any Error)?) -> Void) {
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
    }

    /// A reload started from the main actor, as the reader's is,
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
}
