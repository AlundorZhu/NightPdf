//
//  NightPixelTests.swift
//  NightPdfTests
//

import CoreGraphics
import Foundation
import Testing
@testable import NightPdf

/// Dark pages invert brightness but keep hues: white paper turns 25 gray,
/// black ink 230, and red stays red (the values CoreGraphics gave the PDFKit
/// version of the same maths).
@Suite(.timeLimit(.minutes(1)))
nonisolated struct NightPixelTests {
    /// A 400 x 300 page: white, a black square at (100, 100) and a red
    /// (255, 51, 51) one at (250, 100), each 100 points wide.
    private static let page = TestPDF.make(
        pages: ["<< /Type /Page /Parent 2 0 R /MediaBox [0 0 400 300] /Contents {0} 0 R >>"],
        extras: [[TestPDF.stream("0 0 0 rg 100 100 100 100 re f 1 0.2 0.2 rg 250 100 100 100 re f")]])

    /// Pixel colors at the white, black and red spots (display space, y down).
    private func colors(inverted: Bool) async throws -> [[Int]] {
        let document = try HayroDocument(data: Self.page)
        let image = try #require(await document.thumbnail(page: 0, fitting: CGSize(width: 400, height: 300),
                                                         scale: 1, inverted: inverted))
        let cg = try #require(TestPDF.cgImage(image))
        #expect(cg.width == 400 && cg.height == 300)
        let pixels = TestPDF.rgba(cg)
        return [CGPoint(x: 50, y: 50), CGPoint(x: 150, y: 150), CGPoint(x: 300, y: 150)].map { point in
            let offset = (Int(point.y) * cg.width + Int(point.x)) * 4
            return pixels[offset..<offset + 3].map(Int.init)
        }
    }

    @Test func darkPagesInvertBrightnessAndKeepHues() async throws {
        let colors = try await colors(inverted: true)
        for (color, expected) in zip(colors, [[25, 25, 25], [230, 230, 230], [240, 86, 86]]) {
            #expect(zip(color, expected).allSatisfy { abs($0 - $1) <= 1 }, "\(color) vs \(expected)")
        }
    }

    @Test func lightPagesAreUnchanged() async throws {
        let colors = try await colors(inverted: false)
        for (color, expected) in zip(colors, [[255, 255, 255], [0, 0, 0], [255, 51, 51]]) {
            #expect(zip(color, expected).allSatisfy { abs($0 - $1) <= 1 }, "\(color) vs \(expected)")
        }
    }
}
