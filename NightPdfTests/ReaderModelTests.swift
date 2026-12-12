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
        ReaderModel(data: try data ?? TestPDF.sample(), fileURL: fileURL)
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
                model.didJump(from: PageDestination(pageIndex: index % 9, top: CGFloat(index)),
                              to: PageDestination(pageIndex: (index + 1) % 9))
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
            model.attach(view, layout: .twoUp)
            #expect(view.document === model.document)
            #expect(view.layoutMode == .twoUp)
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
            #expect(model.currentPageIndex == 8)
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

    @Test func currentSectionFollowsThePage() async throws {
        try await ReadingPositionsTests.withTestDefaults {
            let model = try Self.model(TestPDF.outlined())
            func path(_ page: Int) -> [String] {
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
            await Task.yield()   // it's waiting for the executor now
            model.apply(invertsPages: true)
            let stale = try #require(await light.value)
            let dark = try #require(await model.thumbnail(forPage: 0, fitting: size, scale: 2))
            #expect(dark !== stale)
            let again = await model.thumbnail(forPage: 0, fitting: size, scale: 2)
            #expect(again === dark, "drawn in the current colors, it's kept")
        }
    }
}
