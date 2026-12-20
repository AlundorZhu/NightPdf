//
//  PageTextTests.swift
//  NightPdfTests
//

import CoreGraphics
import Foundation
import Testing
@testable import NightPdf

/// Page text geometry: what search highlights, selection and copy are built on.
@Suite(.timeLimit(.minutes(1)))
struct PageTextTests {
    private func tracemonkeyPage(_ index: Int) async throws -> PageText {
        try await HayroDocument(data: TestPDF.fetched("tracemonkey")).text(onPage: index)
    }

    @Test func wordsLinesAndHits() async throws {
        let text = try await tracemonkeyPage(1)
        let lorem = text.string.range(of: "Nested")
        #expect(text.wordRange(at: lorem.location + 2) == lorem)
        #expect(text.string.substring(with: text.wordRange(at: NSMaxRange(lorem))) == " ")
        #expect(text.string.substring(with: text.lineRange(at: 0)) == "Hence, recording and compiling a trace speculates that the path and")
        let line = text.string.substring(with: text.lineRange(at: lorem.location + 2))
        #expect(line.hasPrefix("Nested loops") && line.hasSuffix("VMs. In"))

        // The caret goes before or after the character by its halves.
        let l = try #require(text.quads(for: NSRange(location: lorem.location, length: 1)).first).bounds
        #expect(text.offset(at: CGPoint(x: l.minX + l.width / 4, y: l.midY), nearest: false) == lorem.location)
        #expect(text.offset(at: CGPoint(x: l.maxX - l.width / 4, y: l.midY), nearest: false) == lorem.location + 1)
        // In the margin only the nearest character is found.
        #expect(text.offset(at: CGPoint(x: 20, y: 20), nearest: false) == nil)
        #expect(text.offset(at: CGPoint(x: 20, y: 20), nearest: true) != nil)
        #expect(text.offset(at: CGPoint(x: CGFloat.nan, y: 20), nearest: true) == nil)

        // Out-of-range input is clamped, never trusted.
        #expect(text.lineRects(for: NSRange(location: 5, length: 0)).isEmpty)
        #expect(text.lineRects(for: NSRange(location: NSNotFound, length: 3)).isEmpty)
        #expect(!text.lineRects(for: NSRange(location: text.string.length - 3, length: 100)).isEmpty)
        let last = text.wordRange(at: Int.max)
        #expect(NSMaxRange(last) == text.string.length)
    }
}
