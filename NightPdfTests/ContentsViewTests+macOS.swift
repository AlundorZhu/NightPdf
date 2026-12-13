//
//  ContentsViewTests+macOS.swift
//  NightPdfTests
//

#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import NightPdf

/// The Mac sidebar under clicks sent through its window: a click goes to the
/// clicked entry or page, also when it's the one already selected.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct MacContentsViewTests {
    /// Takes clicks like the key window without becoming it, and stays where
    /// it's put, off every screen.
    private final class KeyWindow: NSWindow {
        override var isKeyWindow: Bool { true }
        override var canBecomeKey: Bool { true }
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }

    /// A sidebar list in a transparent window off screen. Windows that aren't
    /// ordered in drop clicks.
    @MainActor private final class Sidebar {
        let window: KeyWindow

        init(_ content: some View) {
            window = KeyWindow(contentRect: CGRect(x: -20000, y: -20000, width: 260, height: 600), styleMask: [.titled],
                               backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.alphaValue = 0
            window.contentView = NSHostingView(rootView: content)
            window.contentView?.layoutSubtreeIfNeeded()
            window.orderFrontRegardless()
        }

        func close() {
            window.orderOut(nil)
        }

        var table: NSTableView? { Self.table(in: window.contentView) }

        private static func table(in view: NSView?) -> NSTableView? {
            guard let view else { return nil }
            if let table = view as? NSTableView { return table }
            return view.subviews.lazy.compactMap { table(in: $0) }.first
        }

        /// Mouse down and up in the middle of `row`, sent through the window.
        func click(row: Int) throws {
            let table = try #require(table)
            let rect = table.rect(ofRow: row)
            #expect(!rect.isEmpty, "row \(row) is laid out")
            let point = table.convert(CGPoint(x: rect.midX, y: rect.midY), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try #require(NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            }
            settle()
        }

        func settle() {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
        }
    }

    /// Runs `body` with the app reporting itself active; SwiftUI ignores
    /// clicks in an inactive app, which the test host is.
    private static func whileActive(_ body: () async throws -> Void) async throws {
        let method = try #require(class_getInstanceMethod(NSApplication.self, #selector(getter: NSApplication.isActive)))
        let original = method_getImplementation(method)
        let active: @convention(block) (NSApplication) -> Bool = { _ in true }
        method_setImplementation(method, imp_implementationWithBlock(active))
        defer { method_setImplementation(method, original) }
        try await body()
    }

    /// A click on the selected entry goes to its start again (after scrolling
    /// within the section, say); a click on another entry goes there.
    @Test func clickingTheSelectedOutlineEntryGoesToIt() async throws {
        try await ReadingPositionsTests.withTestDefaults {
            try await Self.whileActive {
                let model = ReaderModel(data: TestPDF.outlined(), fileURL: URL(fileURLWithPath: "/NightPdfTests/outline.pdf"))
                model.pageDidChange(2)   // in "2", whose children are collapsed
                var chosen: [Int] = []
                let sidebar = Sidebar(OutlineList(model: model) { chosen.append($0.pageIndex) }.frame(width: 260, height: 600))
                defer { sidebar.close() }
                sidebar.settle()
                let table = try #require(sidebar.table)
                #expect(table.numberOfRows == 3)
                #expect(table.selectedRow == 1, "\"2\" is selected")

                try sidebar.click(row: 1)   // the first click in a window only brings it forward
                chosen = []
                try sidebar.click(row: 1)
                #expect(chosen == [2], "the selected entry")

                chosen = []
                try sidebar.click(row: 0)
                #expect(chosen.last == 0, "another entry")
                #expect(Set(chosen) == [0])
            }
        }
    }

    /// A click on the current page's thumbnail goes to its top; a click on
    /// another goes to that page.
    @Test func clickingTheCurrentPageThumbnailGoesToIt() async throws {
        try await ReadingPositionsTests.withTestDefaults {
            try await Self.whileActive {
                let model = ReaderModel(data: TestPDF.outlined(), fileURL: URL(fileURLWithPath: "/NightPdfTests/pages.pdf"))
                var chosen: [Int] = []
                let sidebar = Sidebar(PagesGrid(model: model) { chosen.append($0) }.frame(width: 260, height: 600))
                defer { sidebar.close() }
                sidebar.settle()
                let table = try #require(sidebar.table)
                #expect(table.numberOfRows == 4)
                #expect(table.selectedRow == 0)

                try sidebar.click(row: 0)   // the first click in a window only brings it forward
                chosen = []
                try sidebar.click(row: 0)
                #expect(chosen == [0], "the current page")

                chosen = []
                try sidebar.click(row: 2)
                #expect(chosen.last == 2, "another page")
                #expect(Set(chosen) == [2])
            }
        }
    }
}
#endif
