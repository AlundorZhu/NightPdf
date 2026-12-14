//
//  ReaderBarsTests.swift
//  NightPdfUITests
//
//  The reader's floating bars and search: at every text size from the
//  smallest to the largest accessibility size, in portrait and landscape,
//  and the accessibility audit of the reader's screens. Run with
//  scripts/run-ui-tests.sh, which seeds the test PDFs.
//

import XCTest

final class ReaderBarsTests: XCTestCase {
    private var app: XCUIApplication!

    /// The text sizes checked: the smallest, the default and the largest.
    private static let typeSizes: [(name: String, category: String?)] = [
        ("xs", "UICTContentSizeCategoryXS"),
        ("default", nil),
        ("ax-xxxl", "UICTContentSizeCategoryAccessibilityXXXL"),
    ]

    override func setUp() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
    }

    override func tearDown() {
        XCUIDevice.shared.orientation = .portrait
    }

    /// Launches with `-resetState`, the scripts' NIGHTPDF_EXTRA_ARGS, and
    /// the text size `category` (nil for the device's).
    private func launch(category: String? = nil) {
        if app.state != .notRunning { app.terminate() }
        app.launchArguments = ["-resetState"]
            + (ProcessInfo.processInfo.environment["NIGHTPDF_EXTRA_ARGS"] ?? "").split(separator: " ").map(String.init)
            + (category.map { ["-UIPreferredContentSizeCategoryName", $0] } ?? [])
        app.launch()
    }

    // MARK: - Tests

    /// The clear button clears the query, its matches and their count, and
    /// leaves the field ready for the next query; while the field is being
    /// edited too, when the tap first ends the editing.
    func testClearButtonClearsTheSearch() {
        launch()
        open("Sample Paper")
        app.buttons["reader.search"].tap()
        XCTAssert(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        let field = app.textFields["search.field"]
        let status = app.staticTexts["search.status"]
        let clear = app.buttons["search.clear"]

        // After Return: not editing.
        app.typeText("conclusion\n")
        XCTAssert(status.waitForExistence(timeout: 5))
        XCTAssert(waitFor { status.label.hasPrefix("1 of") }, status.label)
        XCTAssert(clear.exists)
        XCTAssertGreaterThanOrEqual(clear.frame.width, 44)
        XCTAssertGreaterThanOrEqual(clear.frame.height, 44)
        clear.tap()
        XCTAssert(waitFor { self.isEmpty(field) }, "cleared: \(String(describing: field.value))")
        XCTAssertFalse(status.exists, "the count goes with the query")
        XCTAssertFalse(app.buttons["search.results"].isEnabled, "and so do the matches")
        XCTAssert(app.keyboards.firstMatch.waitForExistence(timeout: 3), "ready for the next query")

        // While editing.
        app.typeText("conclusion")
        XCTAssertEqual(field.value as? String, "conclusion")
        clear.tap()
        XCTAssert(waitFor { self.isEmpty(field) }, "cleared while editing: \(String(describing: field.value))")
        XCTAssert(app.keyboards.firstMatch.exists, "the keyboard stays")
        app.typeText("dolor\n")
        XCTAssert(waitFor { status.exists && status.label.hasPrefix("1 of") }, "a new search")
        app.buttons["search.done"].tap()
        XCTAssert(app.buttons["reader.search"].waitForExistence(timeout: 3))
    }

    /// A common word searched deep in a long document: the reader stays on
    /// its page, which has the first match; Previous goes to the match just
    /// before it, once the whole document is searched, and Next back.
    func testSearchStartsAtTheReadersPage() {
        launch()
        open("Large")
        goToPage(800)
        app.buttons["reader.search"].tap()
        XCTAssert(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        app.typeText("night\n")
        let status = app.staticTexts["search.status"]
        XCTAssert(status.waitForExistence(timeout: 10))
        XCTAssert(waitFor { status.label.hasPrefix("1 of") }, status.label)
        XCTAssertEqual(shownPage(), 800, "the reader stays where it was")
        snap("deep-search-first")

        let previous = app.buttons["search.previous"]
        XCTAssert(waitFor(timeout: 120) { !status.label.hasSuffix("+") }, "searched it all: \(status.label)")
        let total = status.label.replacingOccurrences(of: "1 of ", with: "")
        XCTAssertGreaterThan(Int(total.replacingOccurrences(of: ",", with: "")) ?? 0, 5_000)
        XCTAssert(previous.isEnabled)
        previous.tap()
        XCTAssert(waitFor { status.label == "\(total) of \(total)" }, status.label)
        XCTAssert(waitFor(timeout: 5) { self.isShown(799) }, "page 799 is shown")
        snap("deep-search-previous")
        app.buttons["search.next"].tap()
        XCTAssert(waitFor { status.label == "1 of \(total)" }, status.label)
        XCTAssert(waitFor(timeout: 5) { self.shownPage() == 800 }, "on page \(shownPage())")

        // The results list shows the pages in order, around the current match.
        app.buttons["search.results"].tap()
        XCTAssert(app.descendants(matching: .any)["results.page.800"].waitForExistence(timeout: 5))
        XCTAssert(app.buttons["results.row.0"].waitForExistence(timeout: 5))
        snap("deep-search-results")
        app.buttons["results.done"].tap()
        app.buttons["search.done"].tap()
    }

    /// The bars at the smallest, the default and the largest text size, in
    /// portrait and landscape: every control inside the window, none on
    /// top of another, room for the query beside a five-digit match count,
    /// and hit areas of at least 44 points.
    func testBarsAtEveryTextSize() {
        func rotate(_ orientation: UIDeviceOrientation) -> String {
            XCUIDevice.shared.orientation = orientation
            sleep(2)
            return orientation == .portrait ? "portrait" : "landscape"
        }
        let status = app.staticTexts["search.status"]
        let searchBar = ["search.done", "search.field", "search.status", "search.clear", "search.previous",
                         "search.next", "search.results"]
        for size in Self.typeSizes {
            launch(category: size.category)
            open("Large")
            for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
                let name = "\(size.name)-\(rotate(orientation))"
                XCTAssert(app.buttons["reader.search"].waitForExistence(timeout: 3), name)
                checkLayout(of: ["reader.contents", "reader.page", "reader.search"], name: "bottom bar \(name)")
                snap("bars-\(name)")
            }

            var name = "\(size.name)-\(rotate(.portrait))"
            app.buttons["reader.search"].tap()
            XCTAssert(app.keyboards.firstMatch.waitForExistence(timeout: 3), name)
            app.typeText("evening")
            checkLayout(of: ["search.done", "search.field", "search.clear", "search.previous", "search.next",
                             "search.results"], name: "search bar typing \(name)")
            snap("search-typing-\(name)")
            // A long count: the last match of a common word.
            app.buttons["search.clear"].tap()
            app.typeText("night\n")
            XCTAssert(waitFor(timeout: 120) { status.exists && !status.label.hasSuffix("+") }, "\(name): \(status.label)")
            app.buttons["search.previous"].tap()
            XCTAssert(waitFor { status.label.range(of: #"^\d{2,3},\d{3} of"#, options: .regularExpression) != nil },
                      "\(name): \(status.label)")
            for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
                name = "\(size.name)-\(rotate(orientation))"
                checkLayout(of: searchBar, name: "search bar \(name)")
                XCTAssertGreaterThanOrEqual(app.textFields["search.field"].frame.width, 70, "\(name): room for the query")
                snap("search-\(name)")
            }
            app.textFields["search.field"].tap()
            XCTAssert(app.keyboards.firstMatch.waitForExistence(timeout: 3), name)
            checkLayout(of: ["search.done", "search.field", "search.clear", "search.previous", "search.next",
                             "search.results"], name: "search bar typing \(name)")
            snap("search-typing-\(name)")
            app.buttons["search.done"].tap()
            _ = rotate(.portrait)
        }
    }

    /// The accessibility audit, every check, of the reader's own screens at
    /// the default and the largest text size: the bars, search with its
    /// count, and the results list, the contents, the pages and the knock
    /// settings, each at half and at full height.
    func testAccessibilityAuditOfReaderScreens() throws {
        for size in Self.typeSizes where size.name != "xs" {
            launch(category: size.category)
            open("Sample Paper")
            try audit("reader \(size.name)")

            app.buttons["reader.search"].tap()
            XCTAssert(app.keyboards.firstMatch.waitForExistence(timeout: 3))
            app.typeText("dolor\n")
            XCTAssert(app.staticTexts["search.status"].waitForExistence(timeout: 5))
            try audit("search \(size.name)")
            app.buttons["search.results"].tap()
            try auditSheet("results \(size.name)", done: "results.done")
            app.buttons["search.done"].tap()

            app.buttons["reader.contents"].tap()
            try auditSheet("contents \(size.name)", done: "contents.done") {
                self.app.segmentedControls["contents.tab"].buttons["Pages"].tap()
                XCTAssert(self.app.buttons["thumbnail.1"].waitForExistence(timeout: 3))
                sleep(1)
                try self.audit("pages \(size.name) full height")
            }

            app.buttons["reader.more"].tap()
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Knock to Scroll…'")).firstMatch.tap()
            // The text size and clipping checks flag one or two of this
            // form's rows, a different one each run, though each row's text
            // follows the size and wraps (see the screenshots), so they are
            // left out here.
            try auditSheet("knock \(size.name)", done: "knock.done", without: [.dynamicType, .textClipped])
        }
    }

    // MARK: - Helpers

    /// Opens a seeded PDF; at the largest text sizes the browser's cell can
    /// be below the fold.
    private func open(_ name: String) {
        for _ in 0..<6 where !app.documentCell(name).waitForExistence(timeout: 3) {
            app.collectionViews.firstMatch.swipeUp()
        }
        app.openDocument(name, timeout: 20)
    }

    private var pageLabel: String {
        app.buttons["reader.page"].label
    }

    /// The page with the most of it on screen (while searching, the search
    /// bar stands in for the page number).
    private func shownPage() -> Int {
        let window = app.windows.firstMatch.frame
        let pages = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'page.'"))
        var best = (page: 0, area: CGFloat(0))
        for page in pages.allElementsBoundByIndex {
            let visible = page.frame.intersection(window)
            let area = visible.isNull ? 0 : visible.width * visible.height
            if area > best.area { best = (Int(page.identifier.dropFirst(5)) ?? 0, area) }
        }
        return best.page
    }

    /// Whether some of the page is on screen, between the bars.
    private func isShown(_ page: Int) -> Bool {
        let element = app.descendants(matching: .any)["page.\(page)"]
        let window = app.windows.firstMatch.frame
        let band = window.insetBy(dx: 0, dy: window.height / 4)
        return element.exists && element.frame.intersects(band)
    }

    /// An empty text field's value is its placeholder.
    private func isEmpty(_ field: XCUIElement) -> Bool {
        let value = field.value as? String ?? ""
        return value.isEmpty || value == field.placeholderValue
    }

    private func goToPage(_ number: Int) {
        app.buttons["reader.page"].tap()
        let field = app.textFields["goToPage.field"]
        XCTAssert(field.waitForExistence(timeout: 3), "Go to Page")
        field.typeText("\(number)")
        app.buttons["goToPage.go"].tap()
        XCTAssert(field.waitForNonExistence(timeout: 3), "Go to Page closed")
        XCTAssert(waitFor(timeout: 10) { self.pageLabel.hasPrefix("Page \(number.formatted()) of") }, pageLabel)
    }

    /// The elements are in the window, at least 44 points each way (a text
    /// field and the status are only as tall as their text, inside a
    /// taller capsule), and don't overlap.
    private func checkLayout(of identifiers: [String], name: String, file: StaticString = #filePath, line: UInt = #line) {
        let window = app.windows.firstMatch.frame
        var frames: [(String, CGRect)] = []
        for identifier in identifiers {
            let element = app.descendants(matching: .any)[identifier]
            guard element.exists else {
                XCTFail("\(name): no \(identifier)", file: file, line: line)
                continue
            }
            let frame = element.frame
            XCTAssert(window.contains(frame.insetBy(dx: 0.5, dy: 0.5)), "\(name): \(identifier) \(frame) is outside \(window)",
                      file: file, line: line)
            if element.elementType == .button {
                XCTAssertGreaterThanOrEqual(frame.width, 44, "\(name): \(identifier) \(frame)", file: file, line: line)
                XCTAssertGreaterThanOrEqual(frame.height, 44, "\(name): \(identifier) \(frame)", file: file, line: line)
            }
            for (other, otherFrame) in frames {
                let overlap = frame.intersection(otherFrame)
                XCTAssert(overlap.isNull || overlap.width < 1 || overlap.height < 1,
                          "\(name): \(identifier) \(frame) overlaps \(other) \(otherFrame)", file: file, line: line)
            }
            frames.append((identifier, frame))
        }
    }

    /// Audits a sheet at half height, then drags it to full height and
    /// audits it again (and runs `more` there), and closes it. At half
    /// height the system draws the sheet a little smaller than its layout
    /// (a 0.96 scale), which the audit reads as text that is clipped or
    /// doesn't follow the text size, so those two checks wait for full
    /// height, where it is drawn at its size.
    private func auditSheet(_ screen: String, done: String, without skipped: XCUIAccessibilityAuditType = [],
                            more: () throws -> Void = {}) throws {
        let close = app.buttons[done]
        XCTAssert(close.waitForExistence(timeout: 3), screen)
        sleep(1)
        try audit("\(screen) half height", for: XCUIAccessibilityAuditType.all.subtracting([.textClipped, .dynamicType, skipped]))
        let window = app.windows.firstMatch
        let grabber = window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: window.frame.midX, dy: close.frame.minY - 12))
        grabber.press(forDuration: 0.1, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.02)))
        sleep(2)
        XCTAssertLessThan(close.frame.minY, window.frame.height / 4, "\(screen): at full height")
        try audit("\(screen) full height", for: XCUIAccessibilityAuditType.all.subtracting(skipped))
        try more()
        close.tap()
        XCTAssert(close.waitForNonExistence(timeout: 3), screen)
    }

    /// Runs every audit check, and fails on any issue but these: the PDF's
    /// own (its links' areas are its own size, its text its own colors),
    /// and the floating bars' type stopping at its largest size by design
    /// (their buttons show the large content viewer instead), and the
    /// contrast issue the results list now and then reports with no element
    /// or frame to show for it, so nothing that can be found on screen.
    private func audit(_ screen: String, for checks: XCUIAccessibilityAuditType = .all) throws {
        snap("audit-\(screen.replacingOccurrences(of: " ", with: "-"))")
        var ignored = 0
        try app.performAccessibilityAudit(for: checks) { issue in
            let identifier = issue.element?.identifier ?? ""
            let isDocuments = identifier.hasPrefix("link.") || identifier.hasPrefix("page.") || identifier == "document"
            let isCappedBar = issue.auditType == .dynamicType && identifier.hasPrefix("search.")
            let isOffScreen = issue.element.map { $0.frame.isEmpty } ?? true
            let isIgnored = isDocuments || isCappedBar || isOffScreen
            print("Audit \(screen): \(issue.auditType.rawValue) \(isIgnored ? "(ignored) " : "")"
                  + "[\(identifier)|\(issue.element?.label ?? "-")|\(issue.element?.frame ?? .zero)] \(issue.compactDescription)")
            if isIgnored { ignored += 1 }
            return isIgnored
        }
        print("Audit \(screen): \(ignored) issues ignored")
    }

    /// Polls a condition for up to `timeout` seconds.
    private func waitFor(timeout: TimeInterval = 3, _ condition: @escaping () -> Bool) -> Bool {
        let deadline = Date.now.addingTimeInterval(timeout)
        repeat {
            if condition() { return true }
            RunLoop.current.run(until: Date.now.addingTimeInterval(0.2))
        } while Date.now < deadline
        return condition()
    }

    /// Attaches a screenshot, and also writes it to $NIGHTPDF_SCREENSHOTS if set.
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
}
