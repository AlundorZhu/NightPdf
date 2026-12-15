//
//  DocumentBrowser.swift
//  NightPdfUITests
//
//  The document browser, as every UI test suite finds the seeded PDFs in it.
//  The scripts copy them into the app's Documents folder; a simulator's
//  browser starts there, a real device's may start elsewhere and shows the
//  extension, so the cell is matched either way and the app's folder is
//  opened from the sidebar when needed.
//

import XCTest

extension XCUIApplication {
    /// The browser cell of a seeded PDF ("Sample Paper", not "Sample Paper.pdf").
    func documentCell(_ name: String) -> XCUIElement {
        cells.matching(NSPredicate(format: "identifier IN %@", ["\(name), pdf", "\(name).pdf, pdf"])).firstMatch
    }

    /// Shows the browser folder that holds the seeded PDFs and returns the
    /// cell of `name`, ready to tap.
    @discardableResult
    func showDocumentInBrowser(_ name: String, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let cell = documentCell(name)
        // A real device's browser does not start in the app's own folder, and
        // one left in another folder (or still settling after a document
        // closed) stays there: go to the app's folder until the cell shows.
        var attempts = 0
        while !cell.waitForExistence(timeout: 5), attempts < 3 {
            attempts += 1
            let browse = buttons["Browse"].firstMatch
            if browse.exists { browse.tap() }
            if cell.waitForExistence(timeout: 3) { break }
            let location = cells.matching(NSPredicate(
                format: "identifier IN {'DOC.sidebar.item.On My iPad', 'DOC.sidebar.item.On My iPhone'} OR label IN {'On My iPad', 'On My iPhone'}")).firstMatch
            if location.waitForExistence(timeout: 3) { location.tap() }
            let folder = cells.matching(NSPredicate(format: "label BEGINSWITH 'NightPdf'")).firstMatch
            if folder.waitForExistence(timeout: 3) { folder.tap() }
        }
        XCTAssert(cell.waitForExistence(timeout: 5), "Seed the test PDFs first (scripts/run-ui-tests.sh)",
                  file: file, line: line)
        sleep(2)   // let the browser settle, or the tap can be dropped
        return cell
    }

    /// Opens a seeded PDF and waits for the document view and a page of it.
    func openDocument(_ name: String, timeout: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line) {
        showDocumentInBrowser(name, file: file, line: line).tap()
        XCTAssert(descendants(matching: .any)["document"].waitForExistence(timeout: timeout), "the document view",
                  file: file, line: line)
        XCTAssert(descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'page.'")).firstMatch
            .waitForExistence(timeout: timeout), "a page of it", file: file, line: line)
    }
}
