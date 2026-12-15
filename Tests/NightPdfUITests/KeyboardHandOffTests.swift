//
//  KeyboardHandOffTests.swift
//  NightPdfUITests
//
//  The reader's keyboard hand-offs between the page and the system's text
//  fields (Go to Page, search, the contents sheet) after touching the page,
//  in every layout. Run with scripts/run-ui-tests.sh, which seeds the PDFs.
//

import XCTest

final class KeyboardHandOffTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
    }

    override func tearDown() {
        if app.state != .notRunning { app.terminate() }
    }

    private func launch(_ arguments: [String] = []) {
        if app.state != .notRunning { app.terminate() }
        app.launchArguments = ["-resetState", "-testCopies", "YES"]
            + (ProcessInfo.processInfo.environment["NIGHTPDF_EXTRA_ARGS"] ?? "").split(separator: " ").map(String.init)
            + arguments
        app.launch()
    }

    // MARK: - Tests

    /// What the reader does to the page before asking for a page number.
    private enum Touch: CaseIterable {
        case none, barsTap, link, selection
    }

    /// Go to Page, typed on the (hardware) keyboard and confirmed with a tap
    /// on Go or with Return, after a tap on the page, a link, or a selection
    /// cleared by a tap: the app goes to the page. On a device a tap on Go
    /// brings the on-screen keyboard back while the field gives it up (UIKit
    /// throws there for an alert's field: Go to Page is a sheet).
    func testGoToPageAfterTouchingThePageContinuous() { goToPageAfterTouchingThePage(layout: "continuous") }
    func testGoToPageAfterTouchingThePageTwoUp() { goToPageAfterTouchingThePage(layout: "twoUp") }
    func testGoToPageAfterTouchingThePagePaged() { goToPageAfterTouchingThePage(layout: "paged") }

    private func goToPageAfterTouchingThePage(layout: String) {
        for touch in Touch.allCases {
            launch(["-pageLayout", layout])
            open()
            perform(touch)
            goToPage(3, context: "\(layout), \(touch)")
            goToPage(5, byReturn: true, context: "\(layout), \(touch), again")
        }
    }

    /// Go to Page offers Go only for a page the document has, and Cancel
    /// goes nowhere.
    func testGoToPageTakesOnlyAPageNumber() {
        launch()
        open()
        showBars()
        app.buttons["reader.page"].tap()
        let field = app.textFields["goToPage.field"]
        let go = app.buttons["goToPage.go"]
        XCTAssert(field.waitForExistence(timeout: 3), "Go to Page")
        XCTAssertFalse(go.isEnabled, "nothing typed")
        field.typeText("4")
        XCTAssert(go.isEnabled, "page 4")
        snap("go-to-page")
        field.typeText("0")
        XCTAssertFalse(go.isEnabled, "no page 40")
        app.buttons["goToPage.cancel"].tap()
        XCTAssert(field.waitForNonExistence(timeout: 3), "cancelled")
        XCTAssertEqual(pageNumber(), 1, "still on the first page")
        goToPage(4, context: "after a cancel")
    }

    /// A long press selects a word and shows the edit menu, with no keyboard.
    func testSelectingBringsUpNoKeyboard() {
        launch()
        open()
        perform(.selection)
        page(1).coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.3)).press(forDuration: 1)
        XCTAssert(app.menuItems.firstMatch.waitForExistence(timeout: 3), "a word selected")
        XCTAssertFalse(app.keyboards.firstMatch.waitForExistence(timeout: 2), "no keyboard for the selection")
        goToPage(3, context: "with a selection")
    }

    /// The search field and the contents sheet take and give up the keyboard
    /// after a tap on the page; Go to Page still works after them.
    func testSearchAndContentsAfterTouchingThePage() {
        for layout in ["continuous", "twoUp", "paged"] {
            launch(["-pageLayout", layout])
            open()
            perform(.barsTap)
            showBars()
            app.buttons["reader.search"].tap()
            let field = app.textFields["search.field"]
            XCTAssert(field.waitForExistence(timeout: 3), "\(layout): the search field")
            field.typeText("dolor\n")
            XCTAssert(app.staticTexts["search.status"].waitForExistence(timeout: 5), "\(layout): searched")
            // A tap on the page puts the keyboard away; the field takes it back.
            margin.tap()
            field.tap()
            field.typeText("\n")
            app.buttons["search.next"].tap()
            app.buttons["search.done"].tap()
            XCTAssert(app.buttons["reader.search"].waitForExistence(timeout: 3), "\(layout): search ended")
            XCTAssertEqual(app.state, .runningForeground, "\(layout): still running after the search")

            goToPage(1, context: "\(layout), after the search")
            perform(.link)
            showBars()
            app.buttons["reader.contents"].tap()
            let figures = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Figures'")).firstMatch
            XCTAssert(figures.waitForExistence(timeout: 5), "\(layout): the outline")
            figures.tap()
            XCTAssert(app.buttons["reader.contents"].waitForExistence(timeout: 5), "\(layout): the sheet closed")
            XCTAssertEqual(app.state, .runningForeground, "\(layout): still running after the contents")
            goToPage(3, context: "\(layout), after search and contents")
        }
    }

    // MARK: - Helpers

    private var document: XCUIElement {
        app.descendants(matching: .any)["document"]
    }

    private func page(_ number: Int) -> XCUIElement {
        app.descendants(matching: .any)["page.\(number)"]
    }

    private func open(_ name: String = "Sample Paper") {
        app.openDocument(name)
        XCTAssert(page(1).waitForExistence(timeout: 10), "its first page")
    }

    /// The page's blank right margin, between the bars.
    private var margin: XCUICoordinate {
        document.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5))
    }

    private func showBars() {
        if !app.buttons["reader.more"].exists {
            margin.tap()
            XCTAssert(app.buttons["reader.more"].waitForExistence(timeout: 3), "the bars")
        }
    }

    private func perform(_ touch: Touch) {
        switch touch {
        case .none:
            break
        case .barsTap:
            margin.tap()
            XCTAssert(app.buttons["reader.more"].waitForNonExistence(timeout: 3), "a tap hides the bars")
            margin.tap()
            XCTAssert(app.buttons["reader.more"].waitForExistence(timeout: 3), "another shows them")
        case .link:
            let link = app.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier BEGINSWITH 'link.1.' AND label CONTAINS 'Figures'")).firstMatch
            XCTAssert(link.waitForExistence(timeout: 5), "the link to Figures")
            link.tap()
            XCTAssert(app.buttons["reader.back"].waitForExistence(timeout: 3), "the link jumped")
        case .selection:
            page(1).coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.3)).press(forDuration: 1)
            XCTAssert(app.menuItems.firstMatch.waitForExistence(timeout: 3), "a word selected")
            margin.tap()
            XCTAssert(app.menuItems.firstMatch.waitForNonExistence(timeout: 3), "the tap cleared it")
        }
    }

    /// Types the number on the keyboard and taps Go (or presses Return).
    private func goToPage(_ number: Int, byReturn: Bool = false, context: String) {
        showBars()
        app.buttons["reader.page"].tap()
        let field = app.textFields["goToPage.field"]
        XCTAssert(field.waitForExistence(timeout: 3), "\(context): Go to Page")
        field.typeText(byReturn ? "\(number)\n" : "\(number)")
        if !byReturn { app.buttons["goToPage.go"].tap() }
        XCTAssert(field.waitForNonExistence(timeout: 3), "\(context): Go to Page closed")
        XCTAssertEqual(app.state, .runningForeground, "\(context): the app is still running")
        XCTAssert(waitFor { self.pageNumber() == number }, "\(context): on page \(number), \(label())")
    }

    private func label() -> String {
        app.buttons["reader.page"].exists ? app.buttons["reader.page"].label : "(bars hidden)"
    }

    /// The page the page button names ("Page N of M").
    private func pageNumber() -> Int {
        let words = label().split(separator: " ")
        return words.count > 1 ? Int(words[1].filter(\.isNumber)) ?? 0 : 0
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
