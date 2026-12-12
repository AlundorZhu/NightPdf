//
//  HayroCoreTests.swift
//  NightPdfTests
//

import Foundation
import PDFKit
import Testing
@testable import NightPdf

/// The Rust core links into the app and agrees with PDFKit on the basics.
struct HayroCoreTests {
    @Test func pageCountMatchesPDFKit() throws {
        let data = try Data(contentsOf: Self.sample)
        let document = try #require(PDFDocument(data: data))
        #expect(HayroCore.pageCount(of: data) == document.pageCount)
    }

    @Test func garbageIsNotAPDF() {
        #expect(HayroCore.pageCount(of: Data("not a pdf".utf8)) == nil)
        #expect(HayroCore.pageCount(of: Data()) == nil)
    }

    private static let sample = Bundle(for: BundleToken.self).url(forResource: "sample", withExtension: "pdf")!
    private final class BundleToken {}
}
