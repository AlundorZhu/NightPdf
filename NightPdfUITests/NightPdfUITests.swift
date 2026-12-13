//
//  NightPdfUITests.swift
//  NightPdfUITests
//
//  Run with scripts/run-ui-tests.sh (`all` runs iPhone and iPad), which copies
//  the test PDFs into the app's Documents folder first. The tests find
//  things by accessibility identifier (the document view exposes `page.N`
//  and `link.P.I` elements) and tap inside elements, never at screen
//  coordinates, so they run on any device.
//

import ImageIO
import UIKit
import XCTest

final class NightPdfUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        // A real device may lie in landscape; the tests start upright.
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
        launch()
    }

    /// Launches with `-resetState`, the scripts' NIGHTPDF_EXTRA_ARGS, and `arguments`.
    private func launch(_ arguments: [String] = []) {
        if app.state != .notRunning { app.terminate() }
        app.launchArguments = ["-resetState"]
            + (ProcessInfo.processInfo.environment["NIGHTPDF_EXTRA_ARGS"] ?? "").split(separator: " ").map(String.init)
            + arguments
        app.launch()
    }

    // MARK: - Tests

    func testOpenAndRead() {
        open()
        XCTAssert(document.exists)
        XCTAssertEqual(app.buttons["reader.page"].label, "Page 1 of 9")
        snap("open")
    }

    func testLinkJumpAndReturn() {
        open()
        // Link labels fill in once the page's text has loaded.
        let link = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'link.1.' AND label CONTAINS 'Figures'")).firstMatch
        XCTAssert(link.waitForExistence(timeout: 5), "a link labelled with the text under it")
        link.tap()
        let back = app.buttons["reader.back"]
        XCTAssert(back.waitForExistence(timeout: 3))
        XCTAssertEqual(back.label, "Back to page 1")
        XCTAssertGreaterThan(pageNumber(), 1)
        snap("after-link")

        back.tap()
        XCTAssert(back.waitForNonExistence(timeout: 3))
        XCTAssertEqual(pageNumber(), 1)
        snap("after-back")
    }

    func testChromeToggle() {
        open()
        let contents = app.buttons["reader.contents"]
        XCTAssert(contents.exists)
        // The right margin (blank), between the bars.
        let margin = CGVector(dx: 0.96, dy: normalizedY(ofScreenY: sampledRect(page(1)).midY, in: page(1)))
        tap(page(1), at: margin)
        XCTAssert(contents.waitForNonExistence(timeout: 3), "a tap on the page hides the bars")
        snap("chrome-hidden")
        tap(page(1), at: margin)
        XCTAssert(contents.waitForExistence(timeout: 3), "and another shows them")
    }

    func testContentsAndThumbnails() {
        open()
        app.buttons["reader.contents"].tap()
        let figures = app.buttons
            .matching(NSPredicate(format: "identifier BEGINSWITH 'outline.' AND label CONTAINS 'Figures'")).firstMatch
        XCTAssert(figures.waitForExistence(timeout: 3))
        snap("contents")
        figures.tap()
        let back = app.buttons["reader.back"]
        XCTAssert(back.waitForExistence(timeout: 3))
        XCTAssertGreaterThan(pageNumber(), 1)
        back.tap()
        XCTAssert(back.waitForNonExistence(timeout: 3))
        XCTAssertEqual(pageNumber(), 1)

        app.buttons["reader.contents"].tap()
        let tabs = app.segmentedControls["contents.tab"]
        XCTAssert(tabs.waitForExistence(timeout: 3))
        tabs.buttons["Pages"].tap()
        let thumbnail = app.buttons["thumbnail.6"]
        XCTAssert(thumbnail.waitForExistence(timeout: 3))
        snap("pages")
        thumbnail.tap()
        XCTAssert(back.waitForExistence(timeout: 3))
        XCTAssertEqual(app.buttons["reader.page"].label, "Page 6 of 9")
    }

    func testDarkPagesNoFlash() {
        launch(["-pageAppearance", "dark"])
        open()
        let fitWidth = page(1).frame.width
        let dark = samples(of: screenshot(), in: sampledRect(page(1)))
        XCTAssertFalse(dark.isEmpty)
        XCTAssertLessThan(median(dark.map(luminance)), 60, "the page is dark")
        snap("dark")

        document.pinch(withScale: 2.5, velocity: 2)
        let during = screenshot()
        sleep(1)
        let after = screenshot()
        snap("dark-zoomed")
        for (shot, name) in [(during, "right after the pinch"), (after, "a second later")] {
            let rect = sampledRect(page(1))
            let bright = samples(of: shot, in: rect).filter { $0.r > 240 && $0.g > 240 && $0.b > 240 }
            XCTAssert(bright.isEmpty, "\(bright.count) white pixels \(name) in \(rect)")
        }

        document.doubleTap()
        XCTAssert(waitFor { abs(self.page(1).frame.width - fitWidth) <= 2 }, "double-tap goes back to the fit")
    }

    func testZoom() {
        open()
        let fitWidth = page(1).frame.width
        page(1).doubleTap()
        XCTAssert(waitFor { abs(self.page(1).frame.width / fitWidth - 2) <= 0.1 },
                  "double-tap at the fit doubles it: \(page(1).frame.width) vs \(fitWidth)")
        snap("zoomed")
        document.doubleTap()
        XCTAssert(waitFor { abs(self.page(1).frame.width - fitWidth) <= 2 }, "and double-tap goes back")

        let before = pageNumber()
        document.pinch(withScale: 2, velocity: 2)
        sleep(1)
        XCTAssertEqual(pageNumber(), before, "a pinch keeps the page")
    }

    func testSearch() {
        open()
        // Off-center, so the whole circle must be tappable, not just the glyph.
        tap(app.buttons["reader.search"], at: CGVector(dx: 0.2, dy: 0.8))
        XCTAssert(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        XCTAssertEqual(app.keyboards.count, 1, "search starts with the keyboard up")
        app.typeText("conclusion")
        snap("search-typing")
        app.typeText("\n")
        XCTAssert(app.keyboards.firstMatch.waitForNonExistence(timeout: 3), "Return puts the keyboard away")
        let status = app.staticTexts["search.status"]
        XCTAssert(status.waitForExistence(timeout: 5))
        XCTAssert(waitFor { status.label.range(of: #"^Match 1 of \d+$"#, options: .regularExpression) != nil },
                  status.label)
        snap("search-results")

        app.buttons["search.next"].tap()
        XCTAssert(waitFor { status.label.range(of: #"^Match 2 of \d+$"#, options: .regularExpression) != nil },
                  status.label)
        snap("search-next")

        app.buttons["search.results"].tap()
        XCTAssert(app.descendants(matching: .any)["results.page.7"].waitForExistence(timeout: 3))
        snap("search-list")
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'results.row.'")).firstMatch
        XCTAssert(row.exists)
        row.tap()
        XCTAssert(waitFor { status.label.range(of: #"^Match 1 of \d+$"#, options: .regularExpression) != nil },
                  status.label)

        // Tapping the field brings the keyboard back to refine the search.
        let field = app.textFields["search.field"]
        field.tap()
        XCTAssert(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        XCTAssertEqual(app.keyboards.count, 1)

        app.buttons["search.done"].tap()
        XCTAssert(app.buttons["reader.search"].waitForExistence(timeout: 3), "Done brings the bottom bar back")

        // A phrase that wraps from one line to the next is found ("hendrerit"
        // ends a line on page 3, "sem" starts the next; nowhere else).
        app.buttons["reader.search"].tap()
        XCTAssert(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        app.typeText("hendrerit sem")
        XCTAssertEqual(field.value as? String, "hendrerit sem")
        app.typeText("\n")
        XCTAssert(waitFor { status.label == "Match 1 of 1" }, "cross-line phrase: \(status.label)")
        snap("search-cross-line")
        app.buttons["search.done"].tap()
        XCTAssert(app.buttons["reader.search"].waitForExistence(timeout: 3))
    }

    /// ⌘F on a hardware keyboard, right after opening a document in each
    /// layout: starts a search with the bars hidden too, and during one puts
    /// the focus back in the field.
    func testFindShortcut() {
        let field = app.textFields["search.field"]
        func isFocused() -> Bool { field.value(forKey: "hasKeyboardFocus") as? Bool == true }
        func findWithTheBarsHidden(_ layout: String) {
            open()
            let margin = CGVector(dx: 0.96, dy: normalizedY(ofScreenY: sampledRect(page(1)).midY, in: page(1)))
            tap(page(1), at: margin)
            XCTAssert(app.buttons["reader.contents"].waitForNonExistence(timeout: 3), "\(layout): the bars are hidden")
            commandF()
            XCTAssert(field.waitForExistence(timeout: 3), "\(layout): ⌘F with the bars hidden starts a search")
            XCTAssert(waitFor { isFocused() }, "\(layout): in the field")
        }
        for layout in ["paged", "twoUp"] {
            launch(["-pageLayout", layout])
            findWithTheBarsHidden(layout)
        }
        launch()
        findWithTheBarsHidden("continuous")

        app.typeText("conclusion\n")
        let status = app.staticTexts["search.status"]
        XCTAssert(status.waitForExistence(timeout: 5), "Return searches and leaves the field")
        XCTAssertFalse(isFocused())
        commandF()
        XCTAssert(waitFor { isFocused() }, "⌘F during a search goes back to the field")
        XCTAssertEqual(field.value as? String, "conclusion")
        // A tap on the page puts the keyboard away; ⌘F still finds the field.
        tap(document, at: CGVector(dx: 0.97, dy: 0.5))
        XCTAssert(waitFor { !isFocused() }, "a tap on the page leaves the field")
        commandF()
        XCTAssert(waitFor { isFocused() }, "⌘F after a tap on the page goes back to the field")
        app.buttons["search.done"].tap()
        XCTAssert(app.buttons["reader.search"].waitForExistence(timeout: 3))
    }

    /// A hardware keyboard, right after opening: the arrow keys and space
    /// scroll the scrolling layouts and turn the page in the paged one.
    /// (The simulator never delivers XCTest's Page Up/Down; the hosted
    /// DocumentViewTests press those.)
    func testKeyboardScrolling() {
        for layout in ["continuous", "twoUp"] {
            launch(["-pageLayout", layout])
            open()
            let top = page(1).frame.minY
            for _ in 0..<3 { app.typeKey(.downArrow, modifierFlags: []) }
            XCTAssert(waitFor { self.page(1).frame.minY < top - 20 }, "\(layout): the down arrow scrolls")
            let arrowed = page(1).frame.minY
            app.typeKey(" ", modifierFlags: [])
            XCTAssert(waitFor { !self.page(1).exists || self.page(1).frame.minY < arrowed - 200 },
                      "\(layout): space scrolls a screen")
        }
        launch(["-pageLayout", "paged"])
        open()
        XCTAssertEqual(pageNumber(), 1)
        app.typeKey(.rightArrow, modifierFlags: [])
        XCTAssert(waitFor { self.pageNumber() == 2 }, "paged: the right arrow turns the page")
        app.typeKey(.leftArrow, modifierFlags: [])
        XCTAssert(waitFor { self.pageNumber() == 1 }, "paged: the left arrow turns it back")
    }

    func testLayouts() {
        open()
        chooseLayout("Page by Page")
        document.swipeLeft()
        XCTAssert(waitFor { self.app.buttons["reader.page"].label == "Page 2 of 9" }, app.buttons["reader.page"].label)
        snap("paged")

        chooseLayout("Two Pages")
        XCTAssert(waitFor { self.page(2).exists })
        XCTAssertEqual(app.buttons["reader.page"].label, "Page 2 of 9", "switching keeps the page")
        XCTAssertFalse(app.buttons["reader.back"].exists, "and is not a jump to return from")
        snap("two-up")

        chooseLayout("Vertical Scrolling")
        sleep(1)
        XCTAssertEqual(app.buttons["reader.page"].label, "Page 2 of 9")
        XCTAssertFalse(app.buttons["reader.back"].exists)

        launch(["-pageLayout", "twoUp"])
        open()
        XCTAssert(page(2).waitForExistence(timeout: 5) && page(3).exists)
        XCTAssertEqual(page(2).frame.minY, page(3).frame.minY, accuracy: 0.5, "a spread sits side by side")
        XCTAssertLessThan(page(2).frame.maxX, page(3).frame.minX + 0.5)
        snap("two-up-launch")
    }

    /// The simulator has no accelerometer, so this drives the scroll a knock
    /// triggers through the sheet's Try It buttons.
    func testKnockScrolling() {
        open()
        openKnockSheet()
        snap("knock-settings")
        for _ in 1...3 {
            app.buttons["knock.double"].tap()
            sleep(1)
        }
        snap("knock-forward")
        closeKnockSheet()
        XCTAssertGreaterThan(pageNumber(), 1, "knocks scroll forward")
        XCTAssertFalse(app.buttons["reader.back"].exists, "scrolling isn't a jump to return from")

        // With the sheet away (on iPad its form hides the reader's elements).
        let (top, minY) = topVisiblePage()
        openKnockSheet()
        app.buttons["knock.triple"].tap()
        sleep(1)
        closeKnockSheet()
        XCTAssertGreaterThan(page(top).frame.minY, minY + 1, "a triple knock scrolls back")

        chooseLayout("Page by Page")
        sleep(1)
        let paged = pageNumber()
        openKnockSheet()
        app.buttons["knock.double"].tap()
        sleep(1)
        snap("knock-paged")
        closeKnockSheet()
        XCTAssertEqual(pageNumber(), paged + 1, "a knock turns the page")
    }

    /// Rotated and cropped pages are fully covered by the dark paper.
    func testRotatedAndCroppedPages() {
        launch(["-pageAppearance", "light"])
        open("Edge Cases")
        XCTAssertEqual(app.buttons["reader.page"].label, "Page 1 of 4")
        for n in 1...4 {
            showPage(n)
            snap("edge-light-\(n)")
        }

        launch(["-pageAppearance", "dark"])
        open("Edge Cases")
        for n in 1...4 {
            showPage(n)
            let rect = sampledRect(page(n))
            let shot = screenshot()
            snap("edge-dark-\(n)")
            let pixels = samples(of: shot, in: rect)
            XCTAssertFalse(pixels.isEmpty, "page \(n) is on screen")
            let bright = pixels.filter { $0.r > 240 && $0.g > 240 && $0.b > 240 }
            XCTAssert(bright.isEmpty, "page \(n): \(bright.count) white pixels in \(rect)")
        }
        app.buttons["reader.contents"].tap()
        app.segmentedControls["contents.tab"].buttons["Pages"].tap()
        XCTAssert(app.buttons["thumbnail.4"].waitForExistence(timeout: 3))
        sleep(1)
        snap("edge-thumbnails")
    }

    func testRotateDevice() {
        open()
        app.buttons["reader.contents"].tap()
        app.segmentedControls["contents.tab"].buttons["Pages"].tap()
        let thumbnail = app.buttons["thumbnail.4"]
        XCTAssert(thumbnail.waitForExistence(timeout: 3))
        thumbnail.tap()
        XCTAssert(waitFor { self.app.buttons["reader.page"].label == "Page 4 of 9" })

        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        sleep(2)
        snap("landscape")
        XCTAssertEqual(app.buttons["reader.page"].label, "Page 4 of 9", "rotating keeps the page")
        XCTAssert(page(4).exists && page(4).frame.intersects(app.frame), "and shows it")

        XCUIDevice.shared.orientation = .portrait
        sleep(2)
        XCTAssertEqual(app.buttons["reader.page"].label, "Page 4 of 9")
        XCTAssert(page(4).frame.intersects(app.frame))
    }

    func testAccessibilityAudit() throws {
        open()
        // Text contrast is the PDF's own, and so is the size of its links:
        // a link element covers exactly the link's area on the page (a table
        // of contents line is about 10 points tall at the fit), so small hit
        // areas of `link.*` elements are the document's, not the app's.
        var pdfLinks = 0
        try app.performAccessibilityAudit(for: [.dynamicType, .sufficientElementDescription, .hitRegion,
                                                .elementDetection]) { issue in
            guard issue.auditType == .hitRegion, issue.element?.identifier.hasPrefix("link.") == true else {
                return false
            }
            pdfLinks += 1
            return true
        }
        print("Accessibility audit: \(pdfLinks) small PDF link areas ignored")
    }

    /// Long-press selects a word, Copy copies it, and a tap on the page then
    /// only clears the selection. The selection shows on light and dark pages.
    func testSelectAndCopy() {
        for appearance in ["light", "dark"] {
            launch(["-pageAppearance", appearance, "-testCopies", "YES"])
            open()
            showPage(2)
            let target = bodyText(on: page(2))
            let before = screenshot()
            target.press(forDuration: 1)
            let copy = editMenuItem("Copy")
            XCTAssert(copy.waitForExistence(timeout: 3), "a long press selects and offers Copy")
            XCTAssertEqual(app.keyboards.count, 0, "selecting brings up no keyboard")
            let selected = screenshot()
            snap("select-\(appearance)")
            XCTAssertGreaterThan(selectionPixels(before: before, after: selected, around: target), 20,
                                 "the selection shows on the \(appearance) page")
            copy.tap()
            XCTAssert(waitFor { self.copiedText?.isEmpty == false }, "Copy puts the text on the pasteboard")

            // A tap on the page clears the selection, and does nothing else.
            let contents = app.buttons["reader.contents"]
            XCTAssert(contents.exists)
            target.press(forDuration: 1)
            XCTAssert(editMenuItem("Copy").waitForExistence(timeout: 3))
            tap(page(2), at: CGVector(dx: 0.97, dy: normalizedY(of: target, in: page(2))))
            sleep(1)
            XCTAssert(contents.exists, "the tap only cleared the selection: the bars stay")
            XCTAssertFalse(editMenuItem("Copy").exists)
            snap("select-cleared-\(appearance)")
            tap(page(2), at: CGVector(dx: 0.97, dy: normalizedY(of: target, in: page(2))))
            XCTAssert(contents.waitForNonExistence(timeout: 3), "and the next tap hides the bars again")
        }
    }

    /// Double-tap zooms and never selects; zoomed in, a long press selects a
    /// word, with the handles at its ends (screenshot), and Copy works. A
    /// selection made at the fit shows again after a pinch bounces back to
    /// the fit, and stays on its word through a zoom. (Zooms are double
    /// taps: XCUITest's pinch barely zooms on a real iPad.)
    func testZoomAndSelect() {
        launch(["-pageAppearance", "dark", "-testCopies", "YES"])
        open()
        showPage(2)
        let fitWidth = page(2).frame.width
        let zoomed = { abs(self.page(2).frame.width / fitWidth - 2) <= 0.1 }
        document.doubleTap()
        XCTAssert(waitFor(zoomed), "double-tap zooms")
        sleep(1)
        XCTAssertFalse(editMenuItem("Copy").exists, "and selects nothing")

        let target = bodyText(on: page(2))
        target.press(forDuration: 1)
        let copy = editMenuItem("Copy")
        XCTAssert(copy.waitForExistence(timeout: 3), "a long press selects at 2×")
        XCTAssert(zoomed(), "still zoomed in")
        XCTAssertEqual(app.keyboards.count, 0)
        snap("zoom-select")
        copy.tap()
        XCTAssert(waitFor { self.copiedText?.isEmpty == false }, "Copy works zoomed in")

        // Selected at the fit, then zoomed: the highlight moves with the word.
        document.doubleTap()
        XCTAssert(waitFor { abs(self.page(2).frame.width - fitWidth) <= 2 })
        sleep(1)
        let word = bodyText(on: page(2))
        let unselected = screenshot()
        word.press(forDuration: 1)
        XCTAssert(editMenuItem("Copy").waitForExistence(timeout: 3))
        snap("select-before-zoom")
        // Pinching in at the fit bounces back to it: the selection comes back too.
        document.pinch(withScale: 0.7, velocity: -1)
        sleep(1)
        XCTAssertGreaterThan(selectionPixels(before: unselected, after: screenshot(), around: word), 20,
                             "the selection shows again after the bounce")
        document.doubleTap()
        XCTAssert(waitFor(zoomed), "zoomed in with the selection")
        sleep(1)
        snap("select-after-zoom")
    }

    // MARK: - Helpers

    private var document: XCUIElement {
        app.descendants(matching: .any)["document"]
    }

    private func page(_ number: Int) -> XCUIElement {
        app.descendants(matching: .any)["page.\(number)"]
    }

    /// Opens a seeded file from the browser and waits for its first page.
    private func open(_ name: String = "Sample Paper") {
        app.openDocument(name)
        XCTAssert(page(1).waitForExistence(timeout: 10), "its first page")
    }

    /// A point on body text in the part of a page that is on screen: a
    /// third of the way across, in the middle of the band between the bars.
    private func bodyText(on element: XCUIElement) -> XCUICoordinate {
        element.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: normalizedY(ofScreenY: sampledRect(element).midY,
                                                                                 in: element)))
    }

    private func normalizedY(ofScreenY y: CGFloat, in element: XCUIElement) -> CGFloat {
        (y - element.frame.minY) / max(element.frame.height, 1)
    }

    private func normalizedY(of coordinate: XCUICoordinate, in element: XCUIElement) -> CGFloat {
        normalizedY(ofScreenY: coordinate.screenPoint.y, in: element)
    }

    /// What the app's Copy wrote (`-testCopies`: the app copies into a
    /// pasteboard of its own, never the device's, and shows the text as the
    /// document view's accessibility value).
    private var copiedText: String? {
        document.value as? String
    }

    /// An item of the edit menu.
    private func editMenuItem(_ title: String) -> XCUIElement {
        app.menuItems[title].exists ? app.menuItems[title] : app.menuItems.matching(identifier: title).firstMatch
    }

    /// How many sampled pixels around a point turned bluer (the system's
    /// selection highlight) between two screenshots.
    private func selectionPixels(before: XCUIScreenshot, after: XCUIScreenshot, around point: XCUICoordinate) -> Int {
        let center = point.screenPoint
        let rect = CGRect(x: center.x - 60, y: center.y - 12, width: 120, height: 24)
        let old = samples(of: before, in: rect), new = samples(of: after, in: rect)
        return zip(old, new).filter { old, new in
            (new.b - new.r) - (old.b - old.r) > 25
        }.count
    }

    private func tap(_ element: XCUIElement, at offset: CGVector) {
        element.coordinate(withNormalizedOffset: offset).tap()
    }

    /// The current page number, from the page button (the bars must show).
    private func pageNumber() -> Int {
        let label = app.buttons["reader.page"].label   // "Page N of M"
        let words = label.split(separator: " ")
        return words.count > 1 ? Int(words[1]) ?? 0 : 0
    }

    /// ⌘F on the hardware keyboard. The first synthesized key with a
    /// modifier after a synthesized touch never reaches the app's windows
    /// (in the simulator neither a window's gesture recognizers nor the
    /// first responder got its presses, and the next ⌘F arrived; on the
    /// iPad the first ⌘F fails the same way), so a plain key goes first.
    private func commandF() {
        app.typeKey("x", modifierFlags: [])
        app.typeKey("f", modifierFlags: .command)
    }

    private func chooseLayout(_ title: String) {
        app.buttons["reader.more"].tap()
        app.buttons["Layout"].tap()
        app.buttons[title].tap()
    }

    private func openKnockSheet() {
        app.buttons["reader.more"].tap()
        // A device reads the item with its state ("Knock to Scroll…, Off").
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Knock to Scroll…'")).firstMatch.tap()
        XCTAssert(app.switches["knock.toggle"].waitForExistence(timeout: 3))
        // The Try It section sits below the half-height sheet's fold.
        let last = app.buttons["knock.triple"]
        for _ in 0..<4 where !last.isHittable {
            app.collectionViews.firstMatch.swipeUp()
        }
    }

    private func closeKnockSheet() {
        app.buttons["knock.done"].tap()
        XCTAssert(app.buttons["knock.done"].waitForNonExistence(timeout: 3))
        sleep(1)
    }

    /// The first page element whose frame reaches below the top bar, and its minY.
    private func topVisiblePage() -> (page: Int, minY: CGFloat) {
        let barBottom = app.buttons["reader.more"].frame.maxY
        for n in 1...9 where page(n).exists {
            let frame = page(n).frame
            if frame.maxY > barBottom { return (n, frame.minY) }
        }
        XCTFail("no page on screen")
        return (1, 0)
    }

    /// Scrolls (by swiping) until page `n` fills the band between the bars as far as it can.
    private func showPage(_ n: Int) {
        for _ in 0..<12 {
            let element = page(n)
            if element.exists {
                let rect = sampledRect(element)
                let wanted = min(element.frame.height, band.height) * 0.8
                if rect.height >= wanted { return }
                if element.frame.minY < band.minY && element.frame.maxY < band.maxY {
                    document.swipeDown(velocity: .slow)
                    continue
                }
            }
            document.swipeUp(velocity: .slow)
        }
        sleep(1)
    }

    /// The part of the screen between the bars.
    private var band: CGRect {
        let top = app.buttons["reader.more"].frame.maxY
        let bottomBar = app.buttons["reader.contents"]
        let bottom = bottomBar.exists ? bottomBar.frame.minY : app.frame.maxY
        return CGRect(x: app.frame.minX, y: top, width: app.frame.width, height: max(bottom - top, 0))
    }

    /// Where pixel checks look on a page: its frame between the bars, clear
    /// of the scroll indicator at the screen's right edge.
    private func sampledRect(_ element: XCUIElement) -> CGRect {
        var rect = element.frame.intersection(band)
        rect = rect.intersection(CGRect(x: app.frame.minX, y: app.frame.minY,
                                        width: app.frame.width - 12, height: app.frame.height))
        return rect.isNull ? .zero : rect
    }

    private func screenshot() -> XCUIScreenshot {
        XCUIScreen.main.screenshot()
    }

    private struct Pixel { let r: Int, g: Int, b: Int }

    /// Pixels on a grid (every 3 points) inside a screen rectangle.
    private func samples(of shot: XCUIScreenshot, in rect: CGRect) -> [Pixel] {
        guard rect.width > 1, rect.height > 1,
              let source = CGImageSourceCreateWithData(shot.pngRepresentation as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return [] }
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return [] }
        let scale = CGFloat(width) / app.frame.width
        var pixels: [Pixel] = []
        for y in stride(from: rect.minY + 1, to: rect.maxY - 1, by: 3) {
            for x in stride(from: rect.minX + 1, to: rect.maxX - 1, by: 3) {
                let px = min(max(Int(x * scale), 0), width - 1), py = min(max(Int(y * scale), 0), height - 1)
                let i = (py * width + px) * 4
                pixels.append(Pixel(r: Int(bytes[i]), g: Int(bytes[i + 1]), b: Int(bytes[i + 2])))
            }
        }
        return pixels
    }

    private func luminance(_ pixel: Pixel) -> Double {
        0.299 * Double(pixel.r) + 0.587 * Double(pixel.g) + 0.114 * Double(pixel.b)
    }

    private func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        return sorted.isEmpty ? 0 : sorted[sorted.count / 2]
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

    /// Attaches a screenshot, and also writes it to $NIGHTPDF_SCREENSHOTS if set
    /// (pass TEST_RUNNER_NIGHTPDF_SCREENSHOTS to xcodebuild). A relative folder
    /// is in the runner's tmp folder: on a device, where the script copies it back.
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
