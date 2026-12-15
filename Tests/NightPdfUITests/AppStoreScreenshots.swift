//
//  AppStoreScreenshots.swift
//  NightPdfUITests
//
//  Captures the App Store screenshots. Run with scripts/take-screenshots.sh,
//  which seeds AppStore/showcase.pdf and sets NIGHTPDF_APPSTORE; skipped otherwise.
//  Controls are found by accessibility identifier where they have one.
//

import XCTest

final class AppStoreScreenshots: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["NIGHTPDF_APPSTORE"] != nil,
                          "Run with scripts/take-screenshots.sh")
        continueAfterFailure = false
        app = XCUIApplication()
        // The script runs this test twice: once with the simulator dark (night
        // pages), once light (light pages, NIGHTPDF_LIGHT).
        let appearance = ProcessInfo.processInfo.environment["NIGHTPDF_LIGHT"] != nil ? "light" : "dark"
        // UI_ARGS from the scripts arrive as NIGHTPDF_EXTRA_ARGS.
        app.launchArguments = ["-resetState", "-pageAppearance", appearance]
            + (ProcessInfo.processInfo.environment["NIGHTPDF_EXTRA_ARGS"] ?? "").split(separator: " ").map(String.init)
        app.launch()
    }

    func testScreenshots() {
        app.openDocument("How Owls See in the Dark")
        XCTAssert(app.descendants(matching: .any)["page.1"].waitForExistence(timeout: 10))
        sleep(2)   // tiles

        let contents = app.buttons["reader.contents"]
        let chapter = app.buttons
            .matching(NSPredicate(format: "identifier BEGINSWITH 'outline.' AND label CONTAINS 'Sensitivity at Night'"))
            .firstMatch

        if ProcessInfo.processInfo.environment["NIGHTPDF_LIGHT"] != nil {
            contents.tap()
            XCTAssert(chapter.waitForExistence(timeout: 3))
            chapter.tap()
            sleep(2)
            snap("6-light")
            return
        }

        snap("1-night")

        contents.tap()
        let tabs = app.segmentedControls["contents.tab"]
        XCTAssert(tabs.waitForExistence(timeout: 3))
        tabs.buttons["Pages"].tap()
        sleep(2)
        snap("5-pages")
        app.buttons["thumbnail.2"].tap()
        sleep(1)

        contents.tap()
        XCTAssert(tabs.waitForExistence(timeout: 3))
        tabs.buttons.element(boundBy: 0).tap()   // back to the outline
        sleep(1)
        snap("3-contents")
        chapter.tap()
        sleep(2)
        snap("2-figure")

        app.buttons["reader.search"].tap()
        XCTAssert(app.textFields["search.field"].waitForExistence(timeout: 3))
        app.typeText("eyes\n")
        XCTAssert(app.staticTexts["search.status"].waitForExistence(timeout: 5))
        app.buttons["search.results"].tap()
        sleep(2)
        snap("4-search")
    }

    private func snap(_ name: String) {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)

        if let directory = ProcessInfo.processInfo.environment["NIGHTPDF_SCREENSHOTS"] {
            let url = URL(fileURLWithPath: directory).appendingPathComponent("\(name).png")
            try? screenshot.pngRepresentation.write(to: url)
        }
    }
}
