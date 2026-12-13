//
//  MemoryTests.swift
//  NightPdfUITests
//
//  Memory budgets on the real app: its physical footprint (what `footprint`
//  and the system's memory limits count, not resident size) and its peak
//  since launch. The app reports them itself (`-testFootprint`, see
//  FootprintReport+iOS.swift): on a device the runner can't read another
//  process's. Each test launches the app afresh, so the peak is that test's.
//
//  `MemoryTests` runs with the UI suite. `MemoryScenarioTests` (every
//  scenario, several minutes per device) runs with scripts/run-memory-tests.sh.
//  NIGHTPDF_MEMLOG=<file> appends every reading to a file (pass it as
//  TEST_RUNNER_NIGHTPDF_MEMLOG).
//
//  Budgets (MB of phys_footprint), from what the viewer keeps by design for
//  this device's screen, on top of the app's own baseline: see
//  `MemoryBudget`.
//

import Darwin
import UIKit
import XCTest

/// The budgets for this device's screen, in MB, per scenario, the same as
/// the hosted tests' (NightPdfTests/MemoryTests.swift has the reasoning) on
/// top of the app's own `base`:
/// - `tiles`: the whole 1024 px tiles covering the screen, (columns + 1) ×
///   (rows + 1), each kept once, at most 1.2 × the screen's density at rest.
/// - `screen`: the screen's pixels × 4.
/// - hayro: per worker thread 12 MB (glyph cache, render buffers, a tile
///   in flight), decoded content 8 MB, search strings 8 MB, idle tile
///   buffers (threads + 2) × 4 MB; at the fit, 4 MB a thread (one scale's
///   glyphs). The view's own: 12 MB.
/// - `base`: the app with the document browser and nothing open (measured
///   28 MB on iPhone 17 Pro and iPad Pro 11-inch (M5)), with 12 MB for the
///   system caches built lazily along the way.
/// Nothing depends on the length of the document: large.pdf has 1,500 pages.
nonisolated struct MemoryBudget {
    /// The app with a document browser and nothing open.
    let base: Double
    /// Open and at rest: the screen's tiles and the neighbours' screenful.
    let idle: Double
    /// Moving through pages at the fit (page by page, a selection): pages
    /// leaving the screen keep their tiles until the next check.
    let moving: Double
    /// Flinging and scrolling, rotating: a screen of new tiles lands before
    /// the old ones go.
    let scrolling: Double
    /// Zooming and panning zoomed: tiles being replaced stay under the new
    /// ones, and lower levels are drawn on the way out.
    let zooming: Double
    /// Back in the browser after closing a document: base + what the
    /// allocator can't give back of hayro's caches (half its budget).
    let closed: Double
    /// Growth allowed between the first and the last round of a repeated
    /// action: what the tile limits let the pages keep, plus 15 MB of
    /// fragmentation and lazily built system caches.
    let growth: Double

    init(width: Double, height: Double) {
        let screen = width * height * 4 / 1_048_576
        let tiles = ((width / 1024).rounded(.up) + 1) * ((height / 1024).rounded(.up) + 1) * 4
        let threads = Double(max(2, min(6, ProcessInfo.processInfo.activeProcessorCount - 1)))
        let hayro = threads * 12 + 8 + 8 + (threads + 2) * 4
        let hayroAtFit = threads * 4 + 8 + 8 + (threads + 2) * 4
        base = 28 + 12
        idle = base + tiles + screen + hayro + 12
        moving = base + tiles + 2 * screen + hayroAtFit + 12
        scrolling = base + 2 * tiles + 3 * screen + hayroAtFit + 12
        zooming = base + 3 * tiles + 2 * screen + hayro + 12
        closed = base + hayro / 2
        growth = 2 * screen + 15
    }

    /// The device's pixels, from a screenshot: the test runner's own
    /// `UIScreen` doesn't report the device's (iPhone 17 Pro: 1206 × 2622).
    /// XCTest makes test cases on the main thread.
    static var current: MemoryBudget {
        let shot = MainActor.assumeIsolated { XCUIScreen.main.screenshot().image }
        return MemoryBudget(width: shot.size.width * shot.scale, height: shot.size.height * shot.scale)
    }
}

/// The app's footprint, as it reports it.
nonisolated enum Footprint {
    struct Reading {
        let now: Double
        let peak: Double
    }

    /// From the report's value, "<now> <peak>" in bytes.
    static func parse(_ value: String) -> Reading? {
        let bytes = value.split(separator: " ").compactMap { Double($0) }
        guard bytes.count == 2 else { return nil }
        return Reading(now: bytes[0] / 1_048_576, peak: bytes[1] / 1_048_576)
    }
}

class MemoryTestCase: XCTestCase {
    var app: XCUIApplication!
    let budget = MemoryBudget.current

    override func setUpWithError() throws {
        continueAfterFailure = true
        app = XCUIApplication()
        launch()
    }

    override func tearDown() {
        app.terminate()
    }

    func launch(_ arguments: [String] = []) {
        if app.state != .notRunning { app.terminate() }
        app.launchArguments = ["-resetState", "-testFootprint", "YES"]
            + (ProcessInfo.processInfo.environment["NIGHTPDF_EXTRA_ARGS"] ?? "").split(separator: " ").map(String.init)
            + arguments
        app.launch()
    }

    // MARK: Readings

    /// Reads the footprint after `settle` seconds (tiles in flight land),
    /// logs it and returns it.
    @discardableResult
    func reading(_ label: String, settle: TimeInterval = 1.5) -> Footprint.Reading {
        if settle > 0 { RunLoop.current.run(until: Date.now.addingTimeInterval(settle)) }
        let report = app.otherElements["test.footprint"].firstMatch   // the search UI can show it twice; both read the same process
        guard let value = report.value as? String, let reading = Footprint.parse(value) else {
            XCTFail("no footprint from the app")
            return Footprint.Reading(now: 0, peak: 0)
        }
        let line = String(format: "MEM %@ %@ %@ now %.1f peak %.1f (budget idle %.0f zooming %.0f)",
                          deviceName, name, label, reading.now, reading.peak, budget.idle, budget.zooming)
        print(line)
        if let path = ProcessInfo.processInfo.environment["NIGHTPDF_MEMLOG"],
           let handle = FileHandle(forWritingAtPath: path) ?? {
               FileManager.default.createFile(atPath: path, contents: nil)
               return FileHandle(forWritingAtPath: path)
           }() {
            handle.seekToEndOfFile()
            handle.write(Data((line + "\n").utf8))
            try? handle.close()
        }
        return reading
    }

    func expect(_ reading: Footprint.Reading, now limit: Double? = nil, peak peakLimit: Double? = nil,
                _ label: String, file: StaticString = #filePath, line: UInt = #line) {
        if let limit {
            XCTAssertLessThanOrEqual(reading.now, limit, "\(label): footprint \(reading.now) MB > \(limit) MB",
                                     file: file, line: line)
        }
        if let peakLimit {
            XCTAssertLessThanOrEqual(reading.peak, peakLimit, "\(label): peak \(reading.peak) MB > \(peakLimit) MB",
                                     file: file, line: line)
        }
    }

    private var deviceName: String {
        UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
    }

    // MARK: UI

    var document: XCUIElement {
        app.descendants(matching: .any)["document"]
    }

    func page(_ number: Int) -> XCUIElement {
        app.descendants(matching: .any)["page.\(number)"]
    }

    func showBrowser(containing name: String) {
        app.showDocumentInBrowser(name)
    }

    func open(_ name: String) {
        app.openDocument(name)
    }

    /// Back to the document browser (closes the document).
    func close() {
        if !app.navigationBars.buttons.firstMatch.exists {
            document.tap()   // the bars were hidden
        }
        app.navigationBars.buttons.firstMatch.tap()
    }

    func pageNumber() -> Int {
        let label = app.buttons["reader.page"].label   // "Page N of M"
        let words = label.split(separator: " ")
        return words.count > 1 ? Int(words[1].filter(\.isNumber)) ?? 0 : 0
    }

    func chooseLayout(_ title: String) {
        app.buttons["reader.more"].tap()
        app.buttons["Layout"].tap()
        app.buttons[title].tap()
    }

    /// Zooms in by pinching until the zoom stops growing (12 × fit), pans
    /// around at that zoom, then pinches back out and double-taps to fit.
    func zoomCycle() {
        for _ in 0..<4 { document.pinch(withScale: 3, velocity: 3) }
        for direction in 0..<8 {
            switch direction % 4 {
            case 0: document.swipeLeft(velocity: .fast)
            case 1: document.swipeUp(velocity: .fast)
            case 2: document.swipeRight(velocity: .fast)
            default: document.swipeDown(velocity: .fast)
            }
        }
        for _ in 0..<3 { document.pinch(withScale: 0.4, velocity: -3) }
        document.pinch(withScale: 2, velocity: 2)
        document.doubleTap()
    }

    /// Flings `count` times as fast as a finger does: about twenty pages each.
    /// (The scroll indicator can't be dragged from a test; the hosted
    /// IOSMemoryTests scroll the whole document.)
    func fling(_ count: Int, down: Bool) {
        let velocity = XCUIGestureVelocity(rawValue: 9000)
        for _ in 0..<count {
            let top = document.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
            let bottom = document.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85))
            if down {
                bottom.press(forDuration: 0, thenDragTo: top, withVelocity: velocity, thenHoldForDuration: 0)
            } else {
                top.press(forDuration: 0, thenDragTo: bottom, withVelocity: velocity, thenHoldForDuration: 0)
            }
        }
    }
}

/// Runs with the UI suite: a large document scrolled and zoomed stays in its
/// budget, and closing it gives the memory back.
final class MemoryTests: MemoryTestCase {
    func testLargeDocumentStaysWithinBudget() {
        showBrowser(containing: "Large")
        let base = reading("browser")
        expect(base, now: budget.base, "browser")
        open("Large")
        expect(reading("open", settle: 3), now: budget.idle, "large.pdf open")
        for _ in 0..<12 { document.swipeUp(velocity: .fast) }
        expect(reading("flung"), now: budget.idle, peak: budget.scrolling, "after flinging")
        zoomCycle()
        expect(reading("zoom cycle", settle: 2), now: budget.idle, peak: budget.zooming, "after a zoom cycle")
        close()
        expect(reading("closed", settle: 3), now: budget.closed, "closed")
    }
}

/// Every scenario of the memory review (12-MEMORY.md). Several minutes per
/// device; run with scripts/run-memory-tests.sh.
final class MemoryScenarioTests: MemoryTestCase {
    func testOpenSampleIdle() {
        showBrowser(containing: "Sample Paper")
        reading("browser")
        open("Sample Paper")
        expect(reading("open", settle: 3), now: budget.idle, "sample open")
        expect(reading("idle", settle: 5), now: budget.idle, peak: budget.idle, "sample idle")
    }

    func testOpenLargeIdle() {
        open("Large")
        expect(reading("open", settle: 3), now: budget.idle, "large open")
        expect(reading("idle", settle: 5), now: budget.idle, peak: budget.idle, "large idle")
    }

    func testScrollEndToEndAndFling() {
        open("Large")
        let start = reading("open", settle: 3)
        fling(40, down: true)
        let end = reading("flung down", settle: 3)
        XCTAssertGreaterThan(pageNumber(), 100, "flung far")
        fling(20, down: false)
        let flung = reading("flung back")
        fling(40, down: false)
        let top = reading("back at top", settle: 3)
        for reading in [end, flung, top] {
            expect(reading, now: budget.idle, peak: budget.scrolling, "scrolling")
        }
        XCTAssertLessThan(top.now - start.now, budget.growth, "scrolling the whole document doesn't grow memory")
    }

    func testZoomCycles() {
        open("Sample Paper")
        reading("open", settle: 3)
        var first: Footprint.Reading?
        for cycle in 0..<3 {
            zoomCycle()
            let r = reading("cycle \(cycle)", settle: 2)
            expect(r, now: budget.idle, peak: budget.zooming, "zoom cycle \(cycle)")
            if first == nil { first = r }
        }
        if let first {
            XCTAssertLessThan(reading("end").now - first.now, budget.growth, "zoom cycles don't grow memory")
        }
    }

    func testTwoUpLarge() {
        open("Large")
        chooseLayout("Two Pages")
        reading("two-up", settle: 3)
        for _ in 0..<30 { document.swipeUp(velocity: .fast) }
        expect(reading("flung"), now: budget.idle, peak: budget.scrolling, "two-up")
        zoomCycle()
        expect(reading("zoomed"), now: budget.idle, peak: budget.zooming, "two-up zoom")
    }

    func testPageByPage() {
        open("Large")
        chooseLayout("Page by Page")
        let start = reading("paged", settle: 3)
        for i in 0..<100 {
            document.swipeLeft()
            if i % 25 == 24 { reading("page \(i + 2)", settle: 0.5) }
        }
        let end = reading("after 100 pages")
        expect(end, now: budget.idle, peak: budget.moving, "page by page")
        XCTAssertLessThan(end.now - start.now, budget.growth, "turning pages doesn't grow memory")
    }

    func testSearchLarge() {
        open("Large")
        reading("open", settle: 3)
        app.buttons["reader.search"].tap()
        let field = app.textFields["search.field"]
        XCTAssert(field.waitForExistence(timeout: 5))
        field.typeText("night\n")
        let status = app.staticTexts["search.status"]
        XCTAssert(status.waitForExistence(timeout: 30))
        let deadline = Date.now.addingTimeInterval(60)
        while Date.now < deadline, status.label.hasSuffix("+"), !status.label.hasSuffix("5,000+") {
            RunLoop.current.run(until: Date.now.addingTimeInterval(0.2))
        }
        expect(reading("searched"), now: budget.idle + 20, peak: budget.moving + 20, "searched")
        let next = app.buttons["search.next"]
        for _ in 0..<100 { next.tap() }
        expect(reading("100 matches"), now: budget.idle + 20, peak: budget.moving + 20, "stepping through matches")
        app.buttons["search.done"].tap()
        expect(reading("search ended", settle: 3), now: budget.idle, peak: budget.moving + 20, "search ended")
    }

    func testThumbnailsScrolledFar() {
        open("Large")
        reading("open", settle: 3)
        app.buttons["reader.contents"].tap()
        let tabs = app.segmentedControls["contents.tab"]
        XCTAssert(tabs.waitForExistence(timeout: 10))
        tabs.buttons["Pages"].tap()
        XCTAssert(app.buttons["thumbnail.1"].waitForExistence(timeout: 10))
        app.swipeUp(velocity: .fast)   // expand the sheet
        for i in 0..<60 {
            app.swipeUp(velocity: .fast)
            if i % 20 == 19 { expect(reading("thumbs \(i + 1)", settle: 0.5), now: budget.idle + 50, "thumbnails") }
        }
        expect(reading("thumbs scrolled"), now: budget.idle + 50, peak: budget.idle + 50, "thumbnails")
        app.buttons["contents.done"].tap()
        expect(reading("thumbs closed", settle: 3), now: budget.idle + 50, peak: budget.idle + 50, "thumbnails closed")
    }

    func testSelection() {
        open("Sample Paper")
        reading("open", settle: 3)
        page(1).coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.45)).press(forDuration: 1)
        expect(reading("selected"), now: budget.idle, peak: budget.moving, "selection")
        document.pinch(withScale: 2.5, velocity: 2)
        expect(reading("selected zoomed"), now: budget.idle, peak: budget.zooming, "selection zoomed")
    }

    func testRotateRepeatedly() {
        open("Large")
        let start = reading("open", settle: 3)
        for i in 0..<10 {
            XCUIDevice.shared.orientation = i % 2 == 0 ? .landscapeLeft : .portrait
            sleep(1)
        }
        XCUIDevice.shared.orientation = .portrait
        let end = reading("rotated", settle: 3)
        expect(end, now: budget.idle, peak: budget.scrolling, "rotating")
        XCTAssertLessThan(end.now - start.now, budget.growth, "rotating doesn't grow memory")
    }

    func testReopenTenTimes() {
        showBrowser(containing: "Large")
        let base = reading("browser")
        var closed: [Double] = []
        for i in 0..<10 {
            open("Large")
            for _ in 0..<3 { document.swipeUp(velocity: .fast) }
            reading("open \(i)")
            close()
            closed.append(reading("closed \(i)", settle: 3).now)
        }
        expect(reading("end"), now: budget.closed, peak: budget.scrolling, "after 10 reopens")
        XCTAssertLessThan((closed.last ?? 0) - (closed.first ?? 0), budget.growth, "reopening doesn't leak")
        XCTAssertLessThan((closed.last ?? 0) - base.now, budget.closed - budget.base + budget.growth)
    }

    func testRepeatedScrollingSoak() {
        open("Large")
        let minutes = Double(ProcessInfo.processInfo.environment["NIGHTPDF_SOAK_MINUTES"] ?? "") ?? 3
        let deadline = Date.now.addingTimeInterval(minutes * 60)
        var rounds: [Double] = []
        while Date.now < deadline {
            for _ in 0..<8 { document.swipeUp(velocity: .fast) }
            for _ in 0..<8 { document.swipeDown(velocity: .fast) }
            rounds.append(reading("round \(rounds.count)", settle: 0.5).now)
        }
        expect(reading("soak end"), now: budget.idle, peak: budget.scrolling, "soak")
        if rounds.count > 2 {
            XCTAssertLessThan(rounds.last! - rounds[1], budget.growth, "no growth over \(minutes) minutes")
        }
    }
}
