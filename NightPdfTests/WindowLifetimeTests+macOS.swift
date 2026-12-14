//
//  WindowLifetimeTests+macOS.swift
//  NightPdfTests
//

#if os(macOS)
import AppKit
import Testing
@testable import NightPdf

/// Document windows opened and closed through the app's DocumentGroup: a
/// closed window gives back its document, pages and tiles at once, whatever
/// AppKit and SwiftUI keep of the window itself.
@MainActor
enum DocumentWindows {
    /// What a closed window's reader may still hold, weakly.
    final class Remains {
        weak var window: NSWindow?
        weak var view: DocumentView?
        weak var document: HayroDocument?
        var layers: [Weak<PageLayer>] = []
        var tiles: [Weak<TiledPageLayer>] = []

        var aliveTiles: Int { tiles.filter { $0.object != nil }.count }
    }

    struct Weak<Object: AnyObject> {
        weak var object: Object?
    }

    /// A copy of `data` in a file of its own, so each window is a new document.
    static func file(_ data: Data, named name: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("WindowLifetimeTests", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("\(UUID().uuidString.prefix(8)) \(name)")
        try data.write(to: url)
        return url
    }

    /// The file and the reading position the window saved for it go.
    static func remove(_ url: URL) {
        let key = "readingPositions"
        if var positions = UserDefaults.standard.dictionary(forKey: key) {
            positions[url.resolvingSymlinksInPath().path(percentEncoded: false)] = nil
            UserDefaults.standard.set(positions, forKey: key)
        }
        try? FileManager.default.removeItem(at: url)
    }

    /// Opens the file in a document window, reads in it (a few pages down,
    /// zoomed in), and closes the window as its close button does.
    static func openReadClose(_ url: URL, zooms: Int = 2) async throws -> Remains {
        let remains = Remains()
        let window = try await open(url)
        let view = try #require(documentView(in: window))
        remains.window = window
        remains.view = view
        remains.document = view.document
        view.mac.backingScale = 2   // as on a Retina screen, whatever this Mac's is
        view.viewDidChangeBackingProperties()
        view.go(toPage: min(8, (view.document?.pageCount ?? 1) - 1), addsToHistory: false)
        await settle(0.5)
        for _ in 0..<3 {
            view.keyPage(forward: true)
            await settle(0.15)
        }
        for _ in 0..<zooms {
            view.zoomIn()
            await settle(0.4)
        }
        await settle(0.6)
        remains.layers = view.livePageLayers.values.map { Weak(object: $0) }
        remains.tiles = view.livePageLayers.values.compactMap(\.tiles).map { Weak(object: $0) }
        #expect(remains.aliveTiles > 0, "the pages had tiles before closing")
        window.performClose(nil)
        await settle(1)
        #expect(!window.isVisible, "the window closed")
        return remains
    }

    /// Opens the file in a new window of the app's DocumentGroup, as File >
    /// Open does but without adding it to the Open Recent menu, and waits for
    /// the window to show it (with `documentView`, its pages).
    static func open(_ url: URL, documentView needsView: Bool = true) async throws -> NSWindow {
        let controller = NSDocumentController.shared
        let document = try controller.makeDocument(withContentsOf: url, ofType: "com.adobe.pdf")
        controller.addDocument(document)
        document.makeWindowControllers()
        document.showWindows()
        for _ in 0..<200 {
            await settle(0.05)
            guard let window = document.windowControllers.first?.window, window.isVisible,
                  !needsView || documentView(in: window)?.document != nil
            else { continue }
            window.setFrame(CGRect(x: 40, y: 40, width: 1100, height: 760), display: true)
            await settle(0.8)
            return window
        }
        throw CancellationError()
    }

    static func documentView(in window: NSWindow) -> DocumentView? {
        func find(_ view: NSView) -> DocumentView? {
            if let documentView = view as? DocumentView { return documentView }
            return view.subviews.lazy.compactMap(find).first
        }
        return window.contentView.flatMap(find)
    }

    static func settle(_ seconds: Double) async {
        try? await Task.sleep(for: .seconds(seconds))
    }

    /// Panels the test host may show at launch (an Open panel), which aren't ours.
    static func closePanels() {
        for window in NSApp.windows where window.isVisible && window is NSPanel { window.close() }
    }
}

/// A closed document window lets go of what reading needs, at once: the
/// document (the core's parse and caches), its pages and their tiles. The
/// reading position is saved first.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)))
struct WindowLifetimeTests {
    init() {
        DocumentWindows.closePanels()
    }

    @Test(arguments: ["sample", "long"])
    func aClosedWindowLetsGoOfItsDocument(_ name: String) async throws {
        let data = name == "sample" ? try TestPDF.sample() : MacMemoryTests.document
        let url = try DocumentWindows.file(data, named: "\(name).pdf")
        defer { DocumentWindows.remove(url) }
        let remains = try await DocumentWindows.openReadClose(url)
        await DocumentWindows.settle(1)
        #expect(remains.document == nil, "the closed window's document is alive")
        #expect(remains.aliveTiles == 0, "\(remains.aliveTiles) tiled layers of the closed window are alive")
        #expect(remains.layers.allSatisfy { $0.object?.tiles == nil }, "a page of the closed window has tiles")
        // Saved before the view let go of the document: the spot on the page, not just the page.
        let position = try #require(ReadingPositions.position(for: url.resolvingSymlinksInPath().path(percentEncoded: false)))
        #expect(position.pageIndex >= 8 && position.point != nil, "saved \(position)")
    }

    /// The menu bar keeps the last window's actions once it has closed; they
    /// don't keep its reader.
    @Test func menuActionsDontKeepTheReader() throws {
        weak var weakModel: ReaderModel?
        weak var weakSearch: DocumentSearch?
        var actions: ReaderActions?
        do {
            let model = ReaderModel(data: try TestPDF.sample(), fileURL: nil)
            let search = try #require(model.search)
            weakModel = model
            weakSearch = search
            model.didJump(from: PageDestination(pageIndex: 0), to: PageDestination(pageIndex: 3))
            actions = DocumentReader.actions(model: model, search: search, find: {}, goToPage: {})
            model.close()
        }
        #expect(actions?.goBack != nil)
        #expect(weakModel == nil && weakSearch == nil, "the actions keep the reader")
        actions?.zoomIn()
        actions?.goBack?()
    }

    /// Window tabs and the Dock hide a window without closing it: its reader
    /// stays, with its document.
    @Test func hiddenWindowsKeepTheirDocument() async throws {
        let first = try DocumentWindows.file(try TestPDF.sample(), named: "first.pdf")
        let second = try DocumentWindows.file(try TestPDF.sample(), named: "second.pdf")
        defer {
            DocumentWindows.remove(first)
            DocumentWindows.remove(second)
        }
        let firstWindow = try await DocumentWindows.open(first)
        let secondWindow = try await DocumentWindows.open(second)
        let firstView = try #require(DocumentWindows.documentView(in: firstWindow))
        let secondView = try #require(DocumentWindows.documentView(in: secondWindow))
        firstWindow.addTabbedWindow(secondWindow, ordered: .above)
        firstWindow.tabGroup?.selectedWindow = firstWindow
        await DocumentWindows.settle(1)
        #expect(secondView.document != nil && secondView.window === secondWindow, "a background tab let go of its reader")
        firstWindow.tabGroup?.selectedWindow = secondWindow
        await DocumentWindows.settle(1)
        #expect(firstView.document != nil && firstView.window === firstWindow, "a background tab let go of its reader")
        secondWindow.miniaturize(nil)
        await DocumentWindows.settle(1.5)
        secondWindow.deminiaturize(nil)
        await DocumentWindows.settle(1)
        #expect(secondView.document != nil && secondView.window === secondWindow, "a window in the Dock let go of its reader")
        secondView.zoomIn()
        await DocumentWindows.settle(0.5)
        #expect(!secondView.autoScales, "the reader works after coming back")
        secondWindow.performClose(nil)
        firstWindow.performClose(nil)
        await DocumentWindows.settle(1)
    }
}

/// Opening and closing documents leaves nothing of them in memory, however
/// many. Closed reading windows cost what closed windows that never showed a
/// document cost: while the screen is locked (as on a test Mac) AppKit keeps
/// every closed window, even a bare one, and with it its own memory.
@MainActor @Suite(.serialized, .timeLimit(.minutes(10)), .memoryTests)
struct WindowLifetimeMemoryTests {
    init() {
        DocumentWindows.closePanels()
    }

    /// The footprint (relieved), the allocator's live bytes and the tile
    /// bitmaps (purgeable, in use).
    struct Reading {
        var footprint: Int
        var live: Int
        var tiles: Int

        static func now() async -> Reading {
            await DocumentWindows.settle(0.5)
            HayroDocument.trimAllWorkers()
            await DocumentWindows.settle(0.5)
            let footprint = Footprint.relieved
            var stats = malloc_statistics_t()
            malloc_zone_statistics(nil, &stats)
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
            _ = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            return Reading(footprint: footprint, live: stats.size_in_use, tiles: Int(info.ledger_purgeable_nonvolatile))
        }

        static func - (lhs: Reading, rhs: Reading) -> Reading {
            Reading(footprint: lhs.footprint - rhs.footprint, live: lhs.live - rhs.live, tiles: lhs.tiles - rhs.tiles)
        }
    }

    struct Rounds {
        var after: Reading
        /// Closed windows AppKit still keeps.
        var keptWindows: Int
    }

    static let largePDF = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("TestAssets/large.pdf")

    /// sample.pdf and large.pdf in turn, `count` windows, each read, zoomed
    /// and closed; above the reading before the first.
    func rounds(_ count: Int, log: MemoryLog) async throws -> Rounds {
        let sample = try TestPDF.sample(), large = try Data(contentsOf: Self.largePDF)
        let base = await Reading.now()
        var remains: [DocumentWindows.Remains] = []
        var after = base - base
        for round in 0..<count {
            // A new file each time: the document controller reuses an open one.
            let url = try DocumentWindows.file(round % 2 == 0 ? sample : large,
                                               named: round % 2 == 0 ? "sample.pdf" : "large.pdf")
            defer { DocumentWindows.remove(url) }
            remains.append(try await DocumentWindows.openReadClose(url))
            after = await Reading.now() - base
            log.note("\(count) windows: closed \(round + 1), live \(Footprint.megabytes(after.live)), "
                     + "tiles \(Footprint.megabytes(after.tiles)), "
                     + "alive \(remains.filter { $0.window != nil }.count) windows, "
                     + "\(remains.filter { $0.view != nil }.count) views, \(remains.filter { $0.document != nil }.count) documents",
                     now: after.footprint, peak: after.footprint)
        }
        #expect(remains.allSatisfy { $0.document == nil }, "a closed window's document is alive")
        return Rounds(after: after, keptWindows: remains.filter { $0.window != nil }.count)
    }

    /// Windows of a file that doesn't open (the window, and the reader
    /// without a document), closed: what each adds, and how many of them
    /// AppKit keeps.
    func emptyWindows(_ count: Int, log: MemoryLog) async throws -> (each: Reading, keptWindows: Int) {
        var windows: [DocumentWindows.Weak<NSWindow>] = []
        var readings: [Reading] = []
        for round in 0..<count {
            let url = try DocumentWindows.file(Data("not a PDF".utf8), named: "empty.pdf")
            defer { DocumentWindows.remove(url) }
            let window = try await DocumentWindows.open(url, documentView: false)
            windows.append(DocumentWindows.Weak(object: window))
            window.performClose(nil)
            await DocumentWindows.settle(1)
            readings.append(await Reading.now())
            let added = readings.last! - readings[0]
            log.note("no document: closed \(round + 1), live \(Footprint.megabytes(added.live))", now: added.footprint,
                     peak: added.footprint)
        }
        // From the first on: the first window after others closed shares their leftovers.
        let added = readings.last! - readings[0]
        return (Reading(footprint: max(added.footprint, 0) / (count - 1), live: max(added.live, 0) / (count - 1),
                        tiles: max(added.tiles, 0) / (count - 1)),
                windows.filter { $0.object != nil }.count)
    }

    @Test func closedWindowsAddNothing() async throws {
        let log = MemoryLog(name: "mac windows")
        // The first windows load what every window shares (the document
        // machinery, the menus, the core's threads).
        for name in ["sample.pdf", "large.pdf", "sample.pdf"] {
            let url = try DocumentWindows.file(name == "large.pdf" ? try Data(contentsOf: Self.largePDF) : try TestPDF.sample(),
                                               named: name)
            defer { DocumentWindows.remove(url) }
            _ = try await DocumentWindows.openReadClose(url)
        }
        let empty = try await emptyWindows(5, log: log)
        let three = try await rounds(3, log: log)
        let ten = try await rounds(10, log: log)
        // TEST_RUNNER_NIGHTPDF_MEMHOLD=<seconds> keeps the host here, for
        // leaks, heap, vmmap and footprint.
        if let hold = ProcessInfo.processInfo.environment["NIGHTPDF_MEMHOLD"].flatMap(Double.init) {
            print("MEMHOLD pid \(ProcessInfo.processInfo.processIdentifier)")
            try? await Task.sleep(for: .seconds(hold))
        }

        let mb = Footprint.megabytes
        // A closed window AppKit keeps costs what a window that never showed
        // a document does (`empty`), and the reader's toolbar, which SwiftUI
        // doesn't take down in a closed window (about 2.5 MB live); in the
        // footprint, also what the allocator can't give back of pages a
        // document's allocations shared with the window's. Its document, the
        // pages and their tiles are not in it: large.pdf's alone are 20–30 MB.
        let window = Reading(footprint: empty.each.footprint + (6 << 20), live: empty.each.live + (3 << 20), tiles: 0)
        log.note("empty windows kept \(empty.keptWindows) of 5, each live \(mb(empty.each.live))",
                 now: empty.each.footprint, peak: empty.each.footprint)
        for (count, rounds) in [(3, three), (10, ten)] {
            let kept = rounds.keptWindows
            #expect(rounds.after.tiles <= 1 << 20, "\(count) closed: \(mb(rounds.after.tiles)) MB of tiles")
            #expect(rounds.after.live <= (4 << 20) + kept * window.live,
                    "\(count) closed: \(mb(rounds.after.live)) MB live, \(kept) windows kept")
            #expect(rounds.after.footprint <= (8 << 20) + kept * window.footprint,
                    "\(count) closed: \(mb(rounds.after.footprint)) MB, \(kept) windows kept")
        }
        // No more for each of ten closed windows than for each of three.
        #expect(ten.after.live / 10 <= three.after.live / 3 + (1 << 20),
                "live per closed window: \(mb(ten.after.live / 10)) MB of 10, \(mb(three.after.live / 3)) MB of 3")
        #expect(ten.after.footprint / 10 <= three.after.footprint / 3 + (2 << 20),
                "per closed window: \(mb(ten.after.footprint / 10)) MB of 10, \(mb(three.after.footprint / 3)) MB of 3")
    }
}
#endif
