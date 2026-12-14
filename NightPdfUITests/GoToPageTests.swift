//
//  GoToPageTests.swift
//  NightPdfUITests
//
//  Go to Page's own buttons. Run with scripts/run-ui-tests.sh, which seeds
//  the PDFs.
//

import XCTest

final class GoToPageTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
    }

    override func tearDown() {
        if app.state != .notRunning { app.terminate() }
    }

    /// With the on-screen keyboard up and a page number typed on it, one
    /// touch on Go goes there and one touch on Cancel closes Go to Page: no
    /// keyboard floats over the sheet and takes the first touch (the iPad's
    /// floating number pad did). The hint under the field shows in full (the
    /// iPad's sheet was cut to half its height). Only digits stay, and Return
    /// goes.
    func testGoAndCancelTakeOneTouchOnceTyped() {
        var field = openGoToPage()
        let hint = app.staticTexts["goToPage.hint"]
        XCTAssert(hint.waitForExistence(timeout: 3), "the hint")
        // The sheet: the innermost element around its buttons.
        let sheet = app.otherElements.containing(.button, identifier: "goToPage.cancel").allElementsBoundByIndex.last
        let sheetFrame = sheet?.frame ?? .null
        XCTAssert(sheetFrame.contains(hint.frame), "the hint \(hint.frame) shows in full in the sheet \(sheetFrame)")
        XCTAssert(field.value(forKey: "hasKeyboardFocus") as? Bool == true, "the field has the focus")
        XCTAssert(app.keyboards.firstMatch.waitForExistence(timeout: 5), "the on-screen keyboard")
        // Keys touched on the on-screen keyboard: typeText would put it away
        // (XCTest types as a hardware keyboard on the device). The simulator
        // keeps its keyboard off screen while it takes the Mac's keys.
        #if targetEnvironment(simulator)
        field.typeText("3")
        #else
        app.keyboards.keys["3"].tap()
        #endif
        snap("go-to-page-typed")
        XCTAssertEqual(field.value as? String, "3")
        XCTAssert(app.keyboards.firstMatch.exists, "the keyboard is still up")
        let go = app.buttons["goToPage.go"]
        XCTAssert(waitFor { go.isHittable }, "Go can be touched once a page is typed")
        go.tap()
        XCTAssert(field.waitForNonExistence(timeout: 3), "one touch on Go closed Go to Page")
        XCTAssert(waitFor { self.pageLabel().hasPrefix("Page 3 of") }, pageLabel())

        field = showGoToPage()
        XCTAssert(app.keyboards.firstMatch.waitForExistence(timeout: 5), "the on-screen keyboard")
        #if targetEnvironment(simulator)
        field.typeText("5")
        #else
        app.keyboards.keys["5"].tap()
        #endif
        XCTAssertEqual(field.value as? String, "5")
        XCTAssert(app.keyboards.firstMatch.exists, "the keyboard is still up")
        let cancel = app.buttons["goToPage.cancel"]
        XCTAssert(waitFor { cancel.isHittable }, "Cancel can be touched once a page is typed")
        cancel.tap()
        XCTAssert(field.waitForNonExistence(timeout: 3), "one touch on Cancel closed Go to Page")
        XCTAssert(pageLabel().hasPrefix("Page 3 of"), "Cancel went nowhere: \(pageLabel())")

        field = showGoToPage()
        field.typeText("2x")
        XCTAssertEqual(field.value as? String, "2", "only digits stay")
        field.typeText("\n")
        XCTAssert(field.waitForNonExistence(timeout: 3), "Return closed Go to Page")
        XCTAssert(waitFor { self.pageLabel().hasPrefix("Page 2 of") }, pageLabel())
    }

    /// Opens Sample Paper and Go to Page; returns the page field.
    private func openGoToPage() -> XCUIElement {
        app.launchArguments = ["-resetState", "-testCopies", "YES"]
            + (ProcessInfo.processInfo.environment["NIGHTPDF_EXTRA_ARGS"] ?? "").split(separator: " ").map(String.init)
        app.launch()
        app.openDocument("Sample Paper")
        XCTAssert(app.descendants(matching: .any)["page.1"].waitForExistence(timeout: 10), "its first page")
        return showGoToPage()
    }

    /// Shows the bars if they're hidden and opens Go to Page; returns the
    /// page field.
    private func showGoToPage() -> XCUIElement {
        showBars()
        app.buttons["reader.page"].tap()
        let field = app.textFields["goToPage.field"]
        XCTAssert(field.waitForExistence(timeout: 3), "Go to Page")
        return field
    }

    private func showBars() {
        if !app.buttons["reader.page"].exists {
            app.descendants(matching: .any)["document"].coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).tap()
        }
        XCTAssert(app.buttons["reader.page"].waitForExistence(timeout: 3), "the page button")
    }

    private func pageLabel() -> String {
        app.buttons["reader.page"].exists ? app.buttons["reader.page"].label : "(bars hidden)"
    }

    /// Attaches a screenshot, and also writes it to $NIGHTPDF_SCREENSHOTS if
    /// set (a relative folder is in the runner's tmp folder).
    private func snap(_ name: String) {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let directory = ProcessInfo.processInfo.environment["NIGHTPDF_SCREENSHOTS"], !directory.isEmpty {
            let folder = directory.hasPrefix("/") ? URL(fileURLWithPath: directory)
                                                  : URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(directory)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? screenshot.pngRepresentation.write(to: folder.appendingPathComponent("\(name).png"))
        }
    }

    private func waitFor(timeout: TimeInterval = 5, _ condition: @escaping () -> Bool) -> Bool {
        let deadline = Date.now.addingTimeInterval(timeout)
        repeat {
            if condition() { return true }
            RunLoop.current.run(until: Date.now.addingTimeInterval(0.2))
        } while Date.now < deadline
        return condition()
    }
}
