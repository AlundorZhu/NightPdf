//
//  HayroNightTests.swift
//  NightPdfTests
//

import CoreGraphics
import Foundation
import Testing
@testable import NightPdf

/// Dark pages must be dark right up to their edges, also at a scale that
/// leaves the page size mid-pixel (the white hairline PDFKit used to leave).
@Suite(.timeLimit(.minutes(1)))
nonisolated struct HayroNightTests {
    @Test func invertedThumbnailHasNoWhiteEdge() async throws {
        let blank = TestPDF.make(pages: ["<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>"])
        let document = try HayroDocument(data: blank)
        // 612 x 792 points at 0.3334 -> 204.04 x 264.05 pixels, mid-pixel both ways.
        let image = try #require(await document.thumbnail(page: 0, fitting: CGSize(width: 612, height: 792),
                                                         scale: 0.3334, inverted: true))
        let cg = try #require(TestPDF.cgImage(image))
        let (width, height) = (cg.width, cg.height)
        #expect(width == 205 && height == 265)
        let pixels = TestPDF.rgba(cg)
        for y in [0, height / 2, height - 1] {
            for x in [0, width / 2, width - 1] {
                let offset = (y * width + x) * 4
                let (r, g, b) = (pixels[offset], pixels[offset + 1], pixels[offset + 2])
                #expect(max(r, g, b) < 60, "pixel (\(x), \(y)) is (\(r), \(g), \(b)), not dark")
            }
        }
    }
}
