//
//  ReaderModelTests.swift
//  NightPdfTests
//

import Foundation
import Testing
@testable import NightPdf

/// The reader's state around the document view: history, restoring and
/// saving the position, the current section, thumbnails. Every test reads and
/// writes positions in a defaults suite of its own.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ReaderModelTests {
    private static let fileURL = URL(fileURLWithPath: "/NightPdfTests/reader.pdf")

    private static func model(_ data: Data? = nil) throws -> ReaderModel {
        ReaderModel(data: try data ?? TestPDF.fetched("tracemonkey"), fileURL: fileURL)
    }

    @Test func historyKeepsCrossPageJumpsOnly() async throws {
        try await ReadingPositionsTests.withTestDefaults {
            let model = try Self.model()
            let top = PageDestination(pageIndex: 0, left: 72, top: 700)
            model.didJump(from: top, to: PageDestination(pageIndex: 0, left: 72, top: 300))
            #expect(model.returnStack.isEmpty, "a jump within the page leaves no way back")

            #if os(iOS)
            model.isChromeHidden = true
            #endif
            model.didJump(from: top, to: PageDestination(pageIndex: 4))
            #expect(model.returnStack == [top])
            #if os(iOS)
            #expect(!model.isChromeHidden, "the bars show, with the way back")
            #endif

            model.returnToPrevious()
            #expect(model.returnStack.isEmpty, "going back pops without pushing")
            model.returnToPrevious()
            #expect(model.returnStack.isEmpty)
        }
    }

    @Test func historyIsCapped() async throws {
        try await ReadingPositionsTests.withTestDefaults {
            let model = try Self.model()
            for index in 0..<60 {
                model.didJump(from: PageDestination(pageIndex: index % 14, top: CGFloat(index)),
                              to: PageDestination(pageIndex: (index + 1) % 14))
            }
            #expect(model.returnStack.count == ReaderModel.returnStackLimit)
            #expect(model.returnStack.first?.top == 10, "the oldest are dropped")
            #expect(model.returnStack.last?.top == 59)
            model.clearReturnStack()
            #expect(model.returnStack.isEmpty)
        }
    }

    /// Reopening restores the saved spot; until the view has shown it, the
    /// position on screen (still the first page) isn't saved over it.
    @Test func restoreHoldsSavesUntilItsCompletion() async throws {
        try await ReadingPositionsTests.withTestDefaults {
            let key = Self.fileURL.path(percentEncoded: false)
            let saved = ReadingPositions.Position(pageIndex: 3, point: CGPoint(x: 72, y: 500))
            ReadingPositions.save(saved, for: key)

            let model = try Self.model()
            #expect(model.currentPageIndex == 3)
            let view = DocumentView(frame: .zero)
            model.attach(view, layout: .continuous)
            #expect(view.document === model.document)
            #expect(view.layoutMode == .continuous)
            #expect(model.isRestoring)

            model.pageDidChange(0)
            model.savePosition()
            model.sceneActivityChanged(false)
            #expect(model.isRestoring, "only the restore's completion ends it")
            #expect(ReadingPositions.position(for: key) == saved, "nothing is saved while restoring")

            model.restoreDidFinish()
            #expect(!model.isRestoring)
            model.pageDidChange(5)
            model.savePosition()
            #expect(ReadingPositions.position(for: key)?.pageIndex == 5)
        }
    }

    @Test func nothingToRestoreOnTheFirstPage() async throws {
        try await ReadingPositionsTests.withTestDefaults {
            let model = try Self.model()
            model.attach(DocumentView(frame: .zero), layout: .continuous)
            #expect(!model.isRestoring)
            #expect(model.chosenZoom == nil, "the pages fit the window")
        }
    }

    @Test func savedPageIsClamped() async throws {
        try await ReadingPositionsTests.withTestDefaults {
            let key = Self.fileURL.path(percentEncoded: false)
            ReadingPositions.save(.init(pageIndex: 40, point: CGPoint(x: 1, y: 2)), for: key)
            let model = try Self.model()
            #expect(model.currentPageIndex == 13)
            model.attach(DocumentView(frame: .zero), layout: .continuous)
            #expect(model.isRestoring)
        }
    }

    /// The view tracks the page; the position saved is the page (with the
    /// spot, once the view can tell it).
    @Test func savePositionWritesTheCurrentPage() async throws {
        try await ReadingPositionsTests.withTestDefaults {
            let model = try Self.model()
            model.pageDidChange(6)
            #expect(model.currentPageIndex == 6)
            model.savePosition()
            let key = Self.fileURL.path(percentEncoded: false)
            #expect(ReadingPositions.position(for: key) == .init(pageIndex: 6, point: nil))
        }
    }

    /// A file renamed or moved while open: the position is kept under the
    /// new path at once, and so are later saves; Share uses it.
    @Test func aMovedFileKeepsItsPositionUnderTheNewPath() async throws {
        try await ReadingPositionsTests.withTestDefaults {
            let model = try Self.model()
            let moved = URL(fileURLWithPath: "/NightPdfTests/moved/renamed.pdf")
            model.pageDidChange(6)
            model.fileDidMove(to: moved)
            #expect(model.fileURL == moved)
            let key = moved.path(percentEncoded: false)
            #expect(ReadingPositions.position(for: key)?.pageIndex == 6)
            model.pageDidChange(7)
            model.savePosition()
            #expect(ReadingPositions.position(for: key)?.pageIndex == 7)
            #expect(ReadingPositions.position(for: Self.fileURL.path(percentEncoded: false)) == nil)
        }
    }

    /// One file, two spellings of its path (through a symbolic link, as
    /// `/tmp` is `/private/tmp`): one position.
    @Test func aFileReachedThroughALinkKeepsItsPosition() async throws {
        try await ReadingPositionsTests.withTestDefaults {
            let files = FileManager.default
            let folder = files.temporaryDirectory.appending(path: "ReaderModelTests-\(UUID().uuidString)")
            defer { try? files.removeItem(at: folder) }
            let real = folder.appending(path: "real"), link = folder.appending(path: "link")
            try files.createDirectory(at: real, withIntermediateDirectories: true)
            try files.createSymbolicLink(at: link, withDestinationURL: real)
            let data = try TestPDF.fetched("tracemonkey")
            try data.write(to: real.appending(path: "paper.pdf"))

            let throughLink = ReaderModel(data: data, fileURL: link.appending(path: "paper.pdf"))
            throughLink.pageDidChange(5)
            throughLink.close()
            let direct = ReaderModel(data: data, fileURL: real.appending(path: "paper.pdf"))
            #expect(direct.currentPageIndex == 5)
            direct.pageDidChange(6)
            direct.close()
            #expect(ReaderModel(data: data, fileURL: link.appending(path: "paper.pdf")).currentPageIndex == 6)
        }
    }

    /// Closing (or reloading) the reader saves the position and stops a
    /// search under way, so nothing more arrives for a reader that's gone.
    @Test func closingSavesAndStopsTheSearch() async throws {
        try await ReadingPositionsTests.withTestDefaults {
            let model = try Self.model()
            let search = try #require(model.search)
            search.begin()
            search.query = "the"
            search.submit()
            #expect(search.isFinding)
            model.pageDidChange(3)
            model.close()
            #expect(!search.isFinding)
            #expect(ReadingPositions.position(for: Self.fileURL.path(percentEncoded: false))?.pageIndex == 3)
            try await Task.sleep(for: .milliseconds(500))
            #expect(search.count == 0 && search.highlights.isEmpty)

            // A closed reader keeps no document and searches no more.
            #expect(model.document == nil)
            search.submit()
            #expect(!search.isFinding && search.count == 0)

            // A reload closes the old reader the same way.
            let old = try Self.model()
            let oldSearch = try #require(old.search)
            oldSearch.begin()
            oldSearch.query = "the"
            oldSearch.submit()
            #expect(oldSearch.isFinding)
            let reloaded = old.reopened(with: try TestPDF.fetched("tracemonkey"), document: try HayroDocument(data: TestPDF.fetched("tracemonkey")), fileURL: Self.fileURL)
            #expect(!oldSearch.isFinding && old.document == nil)
            #expect(reloaded.currentPageIndex == 3)
            reloaded.close()
        }
    }

    #if os(macOS)
    /// A file rewritten on disk (a LaTeX build) reopens where the reader
    /// was, at the zoom they chose; at the fit it stays at the fit.
    @Test func aReloadReopensAtTheSameSpotAndZoom() async throws {
        try await ReadingPositionsTests.withTestDefaults {
            let data = try TestPDF.fetched("tracemonkey")
            typealias Harness = MacDocumentViewTests.Harness
            let first = ReaderModel(data: data, fileURL: Self.fileURL)
            let firstHarness = try Harness(data) { first.attach($0, layout: .continuous) }
            let firstView = firstHarness.view
            let fit = try firstHarness.fit()
            #expect(first.chosenZoom == nil, "the pages fit the window")
            first.zoomIn()
            first.zoomIn()
            firstView.go(to: PageDestination(pageIndex: 4, left: 72, top: 500), addsToHistory: false)
            let zoom = try #require(first.chosenZoom)
            #expect(abs(zoom - firstView.zoom) < 1e-6 && zoom > 1.5 * fit)
            let spot = try #require(firstView.readingDestination)
            #expect(spot.pageIndex == 4)

            // Nothing saved yet but the 1 s debounce: the reload saves first.
            let second = first.reopened(with: data, document: try HayroDocument(data: data), fileURL: Self.fileURL)
            let secondHarness = try Harness(data) { second.attach($0, layout: .continuous) }
            let secondView = secondHarness.view
            #expect(!second.isRestoring, "restored on the first layout")
            #expect(abs(secondView.zoom - zoom) < 1e-6 && !secondView.autoScales)
            #expect(second.chosenZoom.map { abs($0 - zoom) < 1e-6 } == true)
            let shown = try #require(secondView.readingDestination)
            #expect(shown.pageIndex == 4 && abs((shown.top ?? 0) - (spot.top ?? 0)) < 1, "\(shown) vs \(spot)")

            second.zoomToFit()
            #expect(second.chosenZoom == nil)
            let third = second.reopened(with: data, document: try HayroDocument(data: data), fileURL: Self.fileURL)
            let thirdHarness = try Harness(data) { third.attach($0, layout: .continuous) }
            let thirdFit = try thirdHarness.fit()
            #expect(thirdHarness.view.autoScales && abs(thirdHarness.view.zoom - thirdFit) < 1e-6)
            #expect(thirdHarness.view.readingDestination?.pageIndex == 4)
            third.close()
        }
    }
    #endif

    /// What tells a reload from DocumentGroup handing over the same contents.
    @Test func contentsFingerprint() throws {
        let data = try TestPDF.fetched("tracemonkey")
        #expect(ContentsFingerprint(data) == ContentsFingerprint(Data(data)))
        var tail = data
        tail[tail.count - 3] ^= 0x01
        #expect(ContentsFingerprint(tail) != ContentsFingerprint(data))
        var head = data
        head[10] ^= 0x01
        #expect(ContentsFingerprint(head) != ContentsFingerprint(data))
        #expect(ContentsFingerprint(data + [0x0A]) != ContentsFingerprint(data))
    }

    @Test func currentSectionFollowsThePage() async throws {
        try await ReadingPositionsTests.withTestDefaults {
            let model = try Self.model(TestPDF.outlined())
            @MainActor func path(_ page: Int) -> [String] {
                model.pageDidChange(page)
                return model.currentOutlinePath().map(\.title)
            }
            #expect(path(0) == ["1", "1.1"])
            #expect(path(1) == ["1", "1.2"])
            #expect(path(2) == ["2"])
            #expect(path(3) == ["2", "2.1"])
            model.savePosition()
        }
    }

    /// A thumbnail that finishes after the page colors changed is shown, but
    /// not kept: the next request draws it again in the new colors.
    @Test func thumbnailFromBeforeAColorChangeIsNotKept() async throws {
        try await ReadingPositionsTests.withTestDefaults {
            let model = try Self.model()
            let size = CGSize(width: 100, height: 130)
            let light = Task { await model.thumbnail(forPage: 0, fitting: size, scale: 2) }
            await Task.yield()   // it's waiting for the core now
            model.apply(invertsPages: true)
            let stale = try #require(await light.value)
            let dark = try #require(await model.thumbnail(forPage: 0, fitting: size, scale: 2))
            #expect(dark !== stale)
            let again = await model.thumbnail(forPage: 0, fitting: size, scale: 2)
            #expect(again === dark, "drawn in the current colors, it's kept")
        }
    }
}
