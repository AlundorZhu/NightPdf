//
//  PerformanceTests.swift
//  NightPdfUITests
//
//  Run with scripts/run-perf-tests.sh, which builds Release and seeds
//  TestAssets/large.pdf (1,500 pages) along with the other test PDFs.
//
//  The tests find the reader's controls by accessibility identifier and time
//  themselves with the app's signposts (Support/Signposts.swift). The
//  document view only exposes the pages on screen to accessibility, so
//  queries stay quick with the large PDF open.
//

import XCTest

final class PerformanceTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        // UI_ARGS from the scripts arrive as NIGHTPDF_EXTRA_ARGS.
        app.launchArguments = ["-resetState"]
            + (ProcessInfo.processInfo.environment["NIGHTPDF_EXTRA_ARGS"] ?? "").split(separator: " ").map(String.init)
    }

    func testLaunch() {
        measure(metrics: [XCTApplicationLaunchMetric(waitUntilResponsive: true)]) {
            app.launch()
        }
    }

    func testOpenSmallDocument() {
        measureOpening("Sample Paper")
    }

    func testOpenLargeDocument() {
        measureOpening("Large")
    }

    func testScrollLargeDocument() {
        app.launch()
        open("Large")
        let options = XCTMeasureOptions()
        options.invocationOptions = [.manuallyStop]
        measure(metrics: [XCTOSSignpostMetric.scrollingAndDecelerationMetric], options: options) {
            document.swipeUp(velocity: .fast)
            stopMeasuring()
            document.swipeDown(velocity: .fast)
        }
    }

    func testShowLargeContents() {
        app.launch()
        open("Large")
        measure(metrics: [signpost("Show Contents")]) {
            app.buttons["reader.contents"].tap()
            let done = app.buttons["contents.done"]
            XCTAssert(done.waitForExistence(timeout: 10))
            done.tap()
            XCTAssert(done.waitForNonExistence(timeout: 5))
        }
    }

    func testScrollLargePageThumbnails() {
        app.launch()
        open("Large")
        app.buttons["reader.contents"].tap()
        let tabs = app.segmentedControls["contents.tab"]
        XCTAssert(tabs.waitForExistence(timeout: 10))
        tabs.buttons["Pages"].tap()
        let first = app.buttons["thumbnail.1"]
        XCTAssert(first.waitForExistence(timeout: 10))
        app.swipeUp(velocity: .fast)   // expand the sheet
        measure(metrics: [signpost("Render Thumbnail")]) {
            app.swipeUp(velocity: .fast)
            sleep(2)
        }
    }

    /// "night" matches about 90,000 times; the search stops at 5,000.
    func testSearchLargeDocument() {
        app.launch()
        open("Large")
        measure(metrics: [signpost("Search")]) {
            app.buttons["reader.search"].tap()
            let field = app.textFields["search.field"]
            XCTAssert(field.waitForExistence(timeout: 5))
            field.typeText("night\n")
            let status = app.staticTexts["search.status"]
            XCTAssert(status.waitForExistence(timeout: 30))
            // "Match 1 of 1,234+" while searching; no "+" when done, or "5,000+" at the cap.
            let deadline = Date.now.addingTimeInterval(60)
            while Date.now < deadline, status.label.hasSuffix("+"), !status.label.hasSuffix("5,000+") {
                RunLoop.current.run(until: Date.now.addingTimeInterval(0.2))
            }
            app.buttons["search.done"].tap()
            XCTAssert(app.buttons["reader.search"].waitForExistence(timeout: 5))
        }
    }

    // MARK: - Helpers

    private var document: XCUIElement {
        app.descendants(matching: .any)["document"]
    }

    private func signpost(_ name: String) -> XCTOSSignpostMetric {
        XCTOSSignpostMetric(subsystem: "com.alundor.NightPdf", category: "Performance", name: name)
    }

    private func measureOpening(_ name: String) {
        app.launch()
        showBrowser(containing: name)
        measure(metrics: [signpost("Open Document"), signpost("Load Document"), signpost("Build Outline")]) {
            open(name)
            // Back to the browser: the navigation bar's back button.
            app.navigationBars.buttons.firstMatch.tap()
            showBrowser(containing: name)
        }
    }

    private func showBrowser(containing name: String) {
        app.showDocumentInBrowser(name)
    }

    /// Opens a document and waits for its first page.
    private func open(_ name: String) {
        app.openDocument(name, timeout: 20)
        XCTAssert(app.descendants(matching: .any)["page.1"].waitForExistence(timeout: 20), "the first page")
    }
}
