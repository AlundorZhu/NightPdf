//
//  HayroDocumentTests.swift
//  NightPdfTests
//

import CoreGraphics
import Foundation
import Testing
@testable import NightPdf
import NightPdfCore

/// The core's document as Swift sees it.
@Suite(.timeLimit(.minutes(1)))
struct HayroDocumentTests {
    /// tracemonkey.pdf: fourteen upright US Letter pages, cropped to the media box.
    @Test func opensTracemonkey() throws {
        let document = try HayroDocument(data: TestPDF.fetched("tracemonkey"))
        #expect(document.pageCount == 14)
        #expect(document.pages.count == 14)
        for geometry in document.pages {
            #expect(geometry.crop == CGRect(x: 0, y: 0, width: 612, height: 792))
            #expect(geometry.size == CGSize(width: 612, height: 792))
            #expect(geometry.rotation == 0)
            // Top left of the crop box is the display origin.
            let topLeft = CGPoint(x: 0, y: 792).applying(geometry.toDisplay)
            #expect(abs(topLeft.x) < 0.01 && abs(topLeft.y) < 0.01)
        }
    }

    /// A document opened right after another closed never gets the old one's
    /// workers (which would render the wrong file), and workers don't keep
    /// their document alive.
    @Test func documentsNeverShareWorkersAndDoNotLeak() async throws {
        weak var closed: HayroDocument?
        do {
            let first = try HayroDocument(data: TestPDF.fetched("tracemonkey"))
            closed = first
            _ = try await first.text(onPage: 1)
        }
        let deadline = ContinuousClock.now + .seconds(30)
        while closed != nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(closed == nil, "the core kept the document alive")

        let second = try HayroDocument(data: TestPDF.text("Second file"))
        let text = try await second.text(onPage: 0)
        #expect((text.string() as NSString) == "Second file")
        #expect(second.image(of: Tile(page: 0, scale: 1, origin: .zero, width: 64, height: 64, night: false)) != nil)
    }
}

/// PDFs for the tests: the fetched ones, bundled, and small files written by hand.
enum TestPDF {
    static func fetched(_ name: String) throws -> Data {
        try Data(contentsOf: Bundle(for: BundleToken.self).url(forResource: name, withExtension: "pdf")!)
    }

    private final class BundleToken {}

    /// Numbered objects (1 = catalog), with an xref table.
    static func make(objects: [String]) -> Data {
        var file = "%PDF-1.4\n"
        var offsets: [Int] = []
        for (index, object) in objects.enumerated() {
            offsets.append(file.utf8.count)
            file += "\(index + 1) 0 obj\n\(object)\nendobj\n"
        }
        let xref = file.utf8.count
        file += "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
        file += offsets.map { String(format: "%010d 00000 n \n", $0) }.joined()
        file += "trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n"
        return Data(file.utf8)
    }

    /// Pages given as page dictionaries (`/Parent 2 0 R`), each optionally
    /// followed by its own extra objects, referenced as `{n}` = the n-th extra
    /// object of that page (0-based).
    static func make(pages: [String], extras: [[String]] = []) -> Data {
        var objects = ["<< /Type /Catalog /Pages 2 0 R >>", ""]
        var kids: [String] = []
        for (index, page) in pages.enumerated() {
            let pageNumber = objects.count + 1
            kids.append("\(pageNumber) 0 R")
            var dictionary = page
            let own = index < extras.count ? extras[index] : []
            for extra in own.indices {
                dictionary = dictionary.replacingOccurrences(of: "{\(extra)}", with: "\(pageNumber + 1 + extra)")
            }
            objects.append(dictionary)
            objects += own
        }
        objects[1] = "<< /Type /Pages /Kids [\(kids.joined(separator: " "))] /Count \(pages.count) >>"
        return make(objects: objects)
    }

    static func stream(_ content: String) -> String {
        "<< /Length \(content.utf8.count) >>\nstream\n\(content)\nendstream"
    }

    /// One 612 x 792 page per string, each showing it in 24 pt Helvetica.
    static func text(_ texts: String...) -> Data {
        text(pages: texts)
    }

    static func text(pages texts: [String]) -> Data {
        let page = "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 << /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >> >> >> /Contents {0} 0 R >>"
        return make(pages: texts.map { _ in page },
                     extras: texts.map { [stream("BT /F1 24 Tf 72 700 Td (\($0)) Tj ET")] })
    }

    /// Four blank pages; 1 (page 0, with 1.1 on 0 and 1.2 on 1 at (72, 700)),
    /// 2 (page 2, with 2.1 on 3), and an entry without title or destination.
    static func outlined() -> Data {
        // 1 catalog, 2 page tree, 3-6 pages, 7 outline root, 8-13 entries.
        let entries: [(title: String?, dest: String?, parent: Int, children: [Int])] = [
            ("1", "[3 0 R /XYZ null null null]", 7, [9, 10]),
            ("1.1", "[3 0 R /Fit]", 8, []),
            ("1.2", "[4 0 R /XYZ 72 700 0]", 8, []),
            ("2", "[5 0 R /FitH 792]", 7, [12]),
            ("2.1", "[6 0 R /XYZ null 500 null]", 11, []),
            (nil, nil, 7, []),
        ]
        var objects = [
            "<< /Type /Catalog /Pages 2 0 R /Outlines 7 0 R >>",
            "<< /Type /Pages /Kids [3 0 R 4 0 R 5 0 R 6 0 R] /Count 4 >>",
        ]
        objects += (0..<4).map { _ in "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>" }
        objects.append("<< /Type /Outlines /First 8 0 R /Last 13 0 R /Count 3 >>")
        for (index, entry) in entries.enumerated() {
            let number = 8 + index
            let siblings = entries.indices.filter { entries[$0].parent == entry.parent }.map { 8 + $0 }
            let position = siblings.firstIndex(of: number)!
            var item = "<< /Parent \(entry.parent) 0 R"
            if let title = entry.title { item += " /Title (\(title))" }
            if let dest = entry.dest { item += " /Dest \(dest)" }
            if position > 0 { item += " /Prev \(siblings[position - 1]) 0 R" }
            if position < siblings.count - 1 { item += " /Next \(siblings[position + 1]) 0 R" }
            if let first = entry.children.first, let last = entry.children.last {
                item += " /First \(first) 0 R /Last \(last) 0 R /Count \(entry.children.count)"
            }
            objects.append(item + " >>")
        }
        return make(objects: objects)
    }

    /// The image's pixels as RGBA bytes, top row first, drawn into a known layout.
    static func rgba(_ image: CGImage) -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        pixels.withUnsafeMutableBytes { buffer in
            let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height,
                                    bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)!
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return pixels
    }
}
