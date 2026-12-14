//
//  ReloadAndResultsTests.swift
//  NightPdfUITests
//
//  The open file rewritten on disk by another tool, and the results list
//  keeping the reader's place. Run with scripts/run-ui-tests.sh, which seeds
//  the test PDFs. The rewrites need the simulator: the test writes into the
//  app's Documents folder from outside the app, as a LaTeX build or a sync
//  client would.
//

import XCTest

final class ReloadAndResultsTests: XCTestCase {
    private var app: XCUIApplication!
    /// Whether the test made the copy of large.pdf it rewrites.
    private var madeReloadFile = false

    override func setUp() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
    }

    override func tearDown() {
        if app.state != .notRunning { app.terminate() }
        if madeReloadFile, let documents = try? Self.documentsFolder() {
            try? FileManager.default.removeItem(at: documents.appending(path: Self.reloadName))
        }
    }

    private func launch() {
        if app.state != .notRunning { app.terminate() }
        app.launchArguments = ["-resetState"]
            + (ProcessInfo.processInfo.environment["NIGHTPDF_EXTRA_ARGS"] ?? "").split(separator: " ").map(String.init)
        app.launch()
    }

    // MARK: - Tests

    /// The open file rewritten in place: by a whole new version, by a half
    /// written file that then stands still before the rest comes, and
    /// several times in a row. The reader shows each finished version, keeps
    /// the one it shows while the file is half written, and stays
    /// responsive throughout (it used to freeze for good at the first one).
    func testRewritingTheOpenFile() throws {
        let documents = try Self.documentsFolder()
        let large = try Data(contentsOf: documents.appending(path: "Large.pdf"))
        let sample = try Data(contentsOf: documents.appending(path: "Sample Paper.pdf"))
        try large.write(to: documents.appending(path: Self.reloadName))
        madeReloadFile = true

        launch()
        open("Reload Me")
        goToPage(600)

        // A whole new version, shorter: shown once it has stood still.
        try Self.overwrite(with: sample)
        XCTAssert(waitFor(timeout: 60) { self.pageLabel().hasSuffix(" of 9") }, "reloaded: \(pageLabel())")
        checkResponsive(pageCount: 9)

        // Half of a file, standing still for longer than the reader waits
        // for a whole one: the reader keeps what it shows.
        try Self.overwrite(with: large.prefix(large.count / 2))
        RunLoop.current.run(until: Date.now.addingTimeInterval(5))
        XCTAssert(pageLabel().hasSuffix(" of 9"), "a half-written file isn't shown: \(pageLabel())")
        // Then the rest of it.
        try Self.overwrite(with: large)
        XCTAssert(waitFor(timeout: 60) { self.pageLabel().hasSuffix(" of 1,500") }, "reloaded: \(pageLabel())")
        checkResponsive(pageCount: 1_500)
        snap("reloaded-whole")

        // Several rewrites in a row, the last a different file.
        for round in 0..<5 {
            try Self.overwrite(with: large + Data("\n% build \(round)\n".utf8))
            RunLoop.current.run(until: Date.now.addingTimeInterval(0.15))
        }
        try Self.overwrite(with: sample)
        XCTAssert(waitFor(timeout: 60) { self.pageLabel().hasSuffix(" of 9") }, "reloaded: \(pageLabel())")
        checkResponsive(pageCount: 9)
    }

    /// "Show Earlier Pages" adds the pages above the list's first, and the
    /// list stays where the reader was: the page that was at the top is
    /// still on screen.
    func testShowEarlierPagesKeepsThePlace() {
        launch()
        open("Large")
        goToPage(800)
        app.buttons["reader.search"].tap()
        XCTAssert(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        app.typeText("night\n")
        let status = app.staticTexts["search.status"]
        XCTAssert(waitFor(timeout: 120) { status.exists && status.label.hasPrefix("1 of") && !status.label.hasSuffix("+") },
                  status.exists ? status.label : "no status")

        app.buttons["search.results"].tap()
        let done = app.buttons["results.done"]
        XCTAssert(done.waitForExistence(timeout: 5))
        let window = app.windows.firstMatch
        window.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: window.frame.midX, dy: done.frame.minY - 12))
            .press(forDuration: 0.1, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.02)))
        XCTAssert(waitFor(timeout: 5) { done.frame.minY < window.frame.height / 4 }, "the sheet at full height")

        let list = app.collectionViews.firstMatch
        XCTAssert(waitFor(timeout: 5) { self.isShown("results.row.0", in: list) }, "opens at the current match")
        let earlier = app.buttons["results.earlier"]
        var swipes = 0
        while !(earlier.exists && earlier.isHittable) && swipes < 200 {
            list.swipeDown(velocity: .fast)
            swipes += 1
        }
        XCTAssert(earlier.isHittable, "Show Earlier Pages, after \(swipes) swipes")
        guard let top = shownHeaders(in: list).first else { return XCTFail("no page header in the list") }
        earlier.tap()
        XCTAssert(waitFor(timeout: 10) { self.isShown("results.page.\(top)", in: list) },
                  "page \(top) stays on screen; shown: \(shownHeaders(in: list))")
        snap("results-after-earlier")
        XCTAssert(waitFor(timeout: 10) {
            list.swipeDown()
            return self.shownHeaders(in: list).contains { $0 < top }
        }, "the earlier pages are above it")
        done.tap()
    }

    // MARK: - Helpers

    private static let reloadName = "Reload Me.pdf"

    /// The app's Documents folder: on the simulator its data container is
    /// beside the test runner's. Looked up each time, as the container can
    /// move while the app first starts after an install (a stale one with
    /// the same identifier may still be there, about to go).
    private static func documentsFolder() throws -> URL {
        #if targetEnvironment(simulator)
        let containers = URL(fileURLWithPath: NSHomeDirectory()).deletingLastPathComponent()
        let candidates = try FileManager.default.contentsOfDirectory(at: containers, includingPropertiesForKeys: nil)
            .filter { container in
                let metadata = container.appending(path: ".com.apple.mobile_container_manager.metadata.plist")
                return NSDictionary(contentsOf: metadata)?["MCMMetadataIdentifier"] as? String == "com.alundor.NightPdf"
            }
            .map { $0.appending(path: "Documents") }
        let seeded = candidates.filter { FileManager.default.fileExists(atPath: $0.appending(path: "Large.pdf").path) }
        if let folder = seeded.first(where: { FileManager.default.fileExists(atPath: $0.appending(path: reloadName).path) })
            ?? seeded.first {
            return folder
        }
        XCTFail("no NightPdf container beside \(containers.path)")
        throw XCTSkip("no NightPdf container")
        #else
        throw XCTSkip("writes the app's file from outside the app, which needs the simulator")
        #endif
    }

    /// Writes `data` over the test's file in place, the way a slow tool does.
    private static func overwrite(with data: Data) throws {
        let file = try documentsFolder().appending(path: reloadName)
        print("ReloadAndResultsTests: writing \(data.count) bytes to \(file.path)")
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: data)
        try handle.close()
    }

    /// The reader answers: Go to Page works, and scrolling changes the page.
    private func checkResponsive(pageCount: Int, file: StaticString = #filePath, line: UInt = #line) {
        goToPage(3, file: file, line: line)
        let before = pageLabel()
        XCTAssert(waitFor(timeout: 30) {
            self.app.windows.firstMatch.swipeUp()
            return self.pageLabel() != before && self.pageLabel().hasSuffix(" of \(pageCount.formatted())")
        }, "scrolls on from \(before): \(pageLabel())", file: file, line: line)
    }

    /// Opens a seeded PDF; the browser's cell can be below the fold.
    private func open(_ name: String) {
        for _ in 0..<6 where !app.documentCell(name).waitForExistence(timeout: 3) {
            app.collectionViews.firstMatch.swipeUp()
        }
        app.openDocument(name, timeout: 20)
    }

    /// "Page N of M", showing the bars first if a scroll hid them.
    private func pageLabel() -> String {
        let button = app.buttons["reader.page"]
        if !button.exists {
            app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.96, dy: 0.5)).tap()
            _ = button.waitForExistence(timeout: 3)
        }
        return button.exists ? button.label : "no page button"
    }

    private func goToPage(_ number: Int, file: StaticString = #filePath, line: UInt = #line) {
        _ = pageLabel()
        app.buttons["reader.page"].tap()
        let field = app.textFields["goToPage.field"]
        XCTAssert(field.waitForExistence(timeout: 10), "Go to Page", file: file, line: line)
        field.typeText("\(number)")
        app.buttons["goToPage.go"].tap()
        XCTAssert(field.waitForNonExistence(timeout: 3), "Go to Page closed", file: file, line: line)
        XCTAssert(waitFor(timeout: 10) { self.pageLabel().hasPrefix("Page \(number.formatted()) of") }, pageLabel(),
                  file: file, line: line)
    }

    /// The pages whose headers are in the list's frame, top to bottom.
    private func shownHeaders(in list: XCUIElement) -> [Int] {
        let frame = list.frame
        return app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'results.page.'"))
            .allElementsBoundByIndex
            .filter { $0.exists && frame.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
            .sorted { $0.frame.minY < $1.frame.minY }
            .compactMap { Int($0.identifier.dropFirst("results.page.".count)) }
    }

    private func isShown(_ identifier: String, in list: XCUIElement) -> Bool {
        let element = app.descendants(matching: .any)[identifier]
        return element.exists && list.frame.contains(CGPoint(x: element.frame.midX, y: element.frame.midY))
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

    /// Polls a condition for up to `timeout` seconds.
    private func waitFor(timeout: TimeInterval = 3, _ condition: @escaping () -> Bool) -> Bool {
        let deadline = Date.now.addingTimeInterval(timeout)
        repeat {
            if condition() { return true }
            RunLoop.current.run(until: Date.now.addingTimeInterval(0.2))
        } while Date.now < deadline
        return condition()
    }
}
