//
//  PageTextTests.swift
//  NightPdfTests
//

import CoreGraphics
import Foundation
import Testing
@testable import NightPdf

/// Page text geometry: what search highlights, selection and copy are built on.
/// Reference values are PDFKit's on the same pages (ParityTests checks the
/// strings themselves against PDFKit).
@Suite(.timeLimit(.minutes(1)))
nonisolated struct PageTextTests {
    private func samplePage(_ index: Int) async throws -> PageText {
        try await HayroDocument(data: TestPDF.sample()).text(onPage: index, lane: .interactive)
    }

    @Test func loremIpsumRectIsPDFKits() async throws {
        let text = try await samplePage(1)
        let range = text.string.range(of: "Lorem ipsum")
        let rects = text.lineRects(for: range)
        #expect(rects.count == 1)
        let rect = try #require(rects.first)
        // PDFKit: (72.0, 682.6, 135.5, 692.3). Glyph boxes use a fixed ascent
        // and descent, so the heights differ slightly.
        #expect(abs(rect.minX - 72.0) <= 0.1 && abs(rect.maxX - 135.5) <= 0.1, "\(rect)")
        #expect(abs(rect.minY - 682.6) <= 0.6 && abs(rect.maxY - 692.3) <= 0.65, "\(rect)")
    }

    @Test func dragSelectionGivesPDFKitsString() async throws {
        let text = try await samplePage(1)
        let start = try #require(text.offset(at: CGPoint(x: 150, y: 700), nearest: true))
        let end = try #require(text.offset(at: CGPoint(x: 300, y: 660), nearest: true))
        let range = NSRange(location: start, length: end - start)
        #expect(text.string.substring(with: range) == """
            lor sit amet, consectetuer adipiscing elit. Ut purus elit, vestibulum ut, placerat
            ac, adipiscing vitae, felis. Curabitur dictum gravida mauris. Nam arcu libero, nonummy eget,
            consectetuer id, vulputate a, magna. Donec veh
            """)
        // PDFKit's line rects: (151.4, …, 540), (72, …, 540), (72, …, 299.5).
        let rects = text.lineRects(for: range)
        #expect(rects.count == 3)
        for (rect, (minX, maxX)) in zip(rects, [(151.4, 540.0), (72.0, 540.0), (72.0, 299.5)]) {
            #expect(abs(rect.minX - minX) < 0.15 && abs(rect.maxX - maxX) < 0.15, "\(rect)")
        }
        // The same quads as rects for straight text.
        #expect(text.quads(for: range).map(\.bounds) == rects)
    }

    @Test func wordsLinesAndHits() async throws {
        let text = try await samplePage(1)
        let lorem = text.string.range(of: "Lorem")
        #expect(text.wordRange(at: lorem.location + 2) == lorem)
        #expect(text.string.substring(with: text.wordRange(at: NSMaxRange(lorem))) == " ")
        #expect(text.string.substring(with: text.lineRange(at: 0)) == "1 Introduction")
        let line = text.string.substring(with: text.lineRange(at: lorem.location + 2))
        #expect(line.hasPrefix("Lorem ipsum dolor sit amet") && line.hasSuffix("placerat"))

        // The caret goes before or after the character by its halves.
        let l = text.items[lorem.location].quad.bounds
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

    @Test func itemsCoverTheStringInOrder() async throws {
        let text = try await samplePage(1)
        var next = 0
        var lines = 0
        for item in text.items {
            #expect(item.range.location == next)
            next = NSMaxRange(item.range)
            #expect(item.isNewline == (text.string.character(at: item.range.location) == 10))
            if item.isNewline { lines += 1 }
        }
        #expect(next == text.string.length)
        #expect(lines == text.string.components(separatedBy: "\n").count - 1)
        #expect(text.items.contains { $0.isSynthetic })
    }

    /// A character outside the Basic Multilingual Plane is one item of two
    /// UTF-16 units; offsets never split it.
    @Test func surrogatePairsAreOneCharacter() async throws {
        let text = try await HayroDocument(data: Self.surrogatePDF()).text(onPage: 0, lane: .interactive)
        #expect(text.string as String == "\u{1D400}x\u{1D400}y")
        #expect(text.items.map(\.range) == [NSRange(location: 0, length: 2), NSRange(location: 2, length: 1),
                                            NSRange(location: 3, length: 2), NSRange(location: 5, length: 1)])
        let first = text.items[0].quad.bounds
        #expect(abs(first.width - 6) < 0.01)
        #expect(text.offset(at: CGPoint(x: first.maxX - 1, y: first.midY), nearest: false) == 2)
        #expect(text.offset(at: CGPoint(x: first.minX + 1, y: first.midY), nearest: false) == 0)
        #expect(text.wordRange(at: 1) == NSRange(location: 0, length: 6))
        let quads = text.quads(for: NSRange(location: 0, length: 2))
        #expect(quads.count == 1 && abs(quads[0].bounds.width - 6) < 0.01)
    }

    @Test func emptyPageHasNoText() async throws {
        let blank = TestPDF.make(pages: ["<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>"])
        let text = try await HayroDocument(data: blank).text(onPage: 0, lane: .interactive)
        #expect(text.string.length == 0)
        #expect(text.items.isEmpty)
        #expect(text.offset(at: CGPoint(x: 100, y: 100), nearest: true) == nil)
        #expect(text.wordRange(at: 3) == NSRange(location: 0, length: 0))
        #expect(text.lineRects(for: NSRange(location: 0, length: 10)).isEmpty)
    }

    /// Helvetica with 500-unit widths; a ToUnicode CMap maps code 0x41 to
    /// U+1D400 (a surrogate pair) and a–z to themselves.
    private static func surrogatePDF() -> Data {
        let cmap = """
            /CIDInit /ProcSet findresource begin 12 dict begin begincmap /CMapName /Test def
            1 begincodespacerange <00> <FF> endcodespacerange
            2 beginbfchar
            <20> <0020>
            <41> <D835DC00>
            endbfchar
            1 beginbfrange <61> <7A> <0061> endbfrange
            endcmap CMapName currentdict /CMap defineresource pop end end
            """
        let widths = Array(repeating: "500", count: 256).joined(separator: " ")
        return TestPDF.make(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F2 4 0 R >> >> /Contents 6 0 R >>",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /FirstChar 0 /LastChar 255 /Widths [\(widths)] /Encoding << /Differences [65 /g65] >> /ToUnicode 5 0 R >>",
            TestPDF.stream(cmap),
            TestPDF.stream("BT /F2 12 Tf 72 700 Td (AxAy) Tj ET"),
        ])
    }
}
