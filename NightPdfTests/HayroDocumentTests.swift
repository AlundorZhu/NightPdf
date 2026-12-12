//
//  HayroDocumentTests.swift
//  NightPdfTests
//

import CoreGraphics
import CoreText
import Foundation
import PDFKit
import Testing
@testable import NightPdf

/// Opening, refusing, outline, links and the per-document executor state of
/// the Rust-backed document.
@Suite(.timeLimit(.minutes(1)))
nonisolated struct HayroDocumentTests {
    @Test func opensSampleWithPDFKitsPageSizes() throws {
        let data = try TestPDF.sample()
        let document = try HayroDocument(data: data)
        let reference = try #require(PDFDocument(data: data))
        #expect(document.pageCount == reference.pageCount)
        #expect(document.pages.count == reference.pageCount)
        for (index, geometry) in document.pages.enumerated() {
            let page = try #require(reference.page(at: index))
            let crop = page.bounds(for: .cropBox)
            #expect(abs(geometry.cropBox.minX - crop.minX) < 0.01 && abs(geometry.cropBox.minY - crop.minY) < 0.01)
            #expect(abs(geometry.size.width - crop.width) < 0.01 && abs(geometry.size.height - crop.height) < 0.01)
            #expect(geometry.rotation == page.rotation)
            // Top left of the crop box is the display origin.
            let topLeft = CGPoint(x: crop.minX, y: crop.maxY).applying(geometry.toDisplay)
            #expect(abs(topLeft.x) < 0.01 && abs(topLeft.y) < 0.01)
        }
        #expect(document.allowsCopying)
    }

    @Test func garbageAndEmptyDataAreInvalid() {
        #expect(throws: HayroDocument.OpenError.invalid) { try HayroDocument(data: Data("not a pdf".utf8)) }
        #expect(throws: HayroDocument.OpenError.invalid) { try HayroDocument(data: Data()) }
        #expect(!HayroDocument.isOpenable(Data()))
        #expect(!HayroDocument.isOpenable(Data("%PDF-1.4 nothing".utf8)))
    }

    @Test func pageRotationAndCropComeFromTheFile() throws {
        let page = "<< /Type /Page /Parent 2 0 R /MediaBox [-100 -50 512 742] /CropBox [50 100 400 600] /Rotate 90 >>"
        let document = try HayroDocument(data: TestPDF.make(pages: [page]))
        let geometry = try #require(document.pages.first)
        #expect(geometry.rotation == 90)
        #expect(geometry.cropBox == CGRect(x: 50, y: 100, width: 350, height: 500))
        #expect(geometry.size == CGSize(width: 500, height: 350))
        #expect(geometry == PageGeometry(cropBox: geometry.cropBox, rotation: 90))
    }

    @Test func userPasswordIsRequiredOwnerPasswordIsNot() throws {
        let locked = try TestPDF.encrypted(user: "user", owner: "owner")
        #expect(throws: HayroDocument.OpenError.passwordRequired) { try HayroDocument(data: locked) }
        #expect(!HayroDocument.isOpenable(locked))

        let ownerOnly = try HayroDocument(data: TestPDF.encrypted(user: nil, owner: "owner"))
        #expect(ownerOnly.pageCount == 1)
        #expect(ownerOnly.allowsCopying)

        let noCopy = try HayroDocument(data: TestPDF.encrypted(user: nil, owner: "owner", allowsCopying: false))
        #expect(noCopy.pageCount == 1)
        #expect(!noCopy.allowsCopying)
    }

    @Test func emptyPageTreeIsEmpty() {
        let objects = ["<< /Type /Catalog /Pages 2 0 R >>", "<< /Type /Pages /Kids [] /Count 0 >>"]
        let data = TestPDF.make(objects: objects)
        #expect(throws: HayroDocument.OpenError.empty) { try HayroDocument(data: data) }
        #expect(!HayroDocument.isOpenable(data))
    }

    /// A file being written (LaTeX, an editor saving) must not replace the one on screen.
    @Test func truncatedFileIsNotOpenable() throws {
        let data = try TestPDF.sample()
        #expect(HayroDocument.isOpenable(data))
        #expect(!HayroDocument.isOpenable(data.prefix(data.count / 2)))
        #expect(!HayroDocument.isOpenable(data.prefix(1024)))
    }

    @Test func nestedOutlineHasPreorderIdsTitlesAndPages() throws {
        let document = try HayroDocument(data: TestPDF.outlined())
        func flat(_ nodes: [HayroDocument.OutlineNode]) -> [HayroDocument.OutlineNode] {
            nodes.flatMap { [$0] + flat($0.children ?? []) }
        }
        let nodes = flat(document.outline)
        #expect(document.outline.map(\.title) == ["1", "2", "Untitled"])
        #expect(nodes.map(\.title) == ["1", "1.1", "1.2", "2", "2.1", "Untitled"])
        #expect(nodes.map(\.id) == [1, 2, 3, 4, 5, 6])
        #expect(nodes.map { document.outlinePageIndices[$0.id] } == [0, 0, 1, 2, 3, nil])
        #expect(nodes.map { $0.children?.count } == [2, nil, nil, 1, nil, nil])
        #expect(nodes[2].destination == PageDestination(pageIndex: 1, left: 72, top: 700))
        #expect(nodes[0].destination == PageDestination(pageIndex: 0))
        #expect(nodes[5].destination == nil)
    }

    @Test func sampleFirstPageLinks() throws {
        let document = try HayroDocument(data: TestPDF.sample())
        let links = document.links(onPage: 0)
        #expect(links.count == 12)
        let goTos = links.compactMap { if case .goTo(let d) = $0.action { d } else { nil } }
        let urls = links.compactMap { if case .url(let u) = $0.action { u } else { nil } }
        #expect(goTos.count == 10)
        #expect(urls == [URL(string: "https://www.apple.com")!, URL(string: "https://www.apple.com")!])
        #expect(goTos.first == PageDestination(pageIndex: 1, left: 72, top: 720))
        let first = try #require(links.first)
        #expect(abs(first.rect.minX - 71) < 0.1 && abs(first.rect.maxY - 548.32) < 0.1)
        #expect(first.contains(CGPoint(x: first.rect.midX, y: first.rect.midY)))
        #expect(!first.contains(CGPoint(x: first.rect.maxX + 3, y: first.rect.midY)))
        #expect(first.contains(CGPoint(x: first.rect.maxX + 3, y: first.rect.midY), slop: 4))
        #expect(document.links(onPage: 3).isEmpty)
        #expect(document.links(onPage: 99).isEmpty)
        #expect(document.links(onPage: 0) == links)
    }

    /// A document opened right after another closed never gets the old one's
    /// workers (which would render the wrong file), and workers don't keep
    /// their document alive.
    @Test func documentsNeverShareWorkersAndDoNotLeak() async throws {
        weak var closed: HayroDocument?
        var firstID: UInt64 = 0
        do {
            let first = try HayroDocument(data: TestPDF.sample())
            firstID = first.id
            closed = first
            _ = try await first.text(onPage: 1, lane: .interactive)
            #expect(await first.thumbnail(page: 0, fitting: CGSize(width: 60, height: 80), scale: 2, inverted: false) != nil)
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while closed != nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(closed == nil, "the executor kept the document alive")

        let second = try HayroDocument(data: TestPDF.text("Second file"))
        #expect(second.id != firstID)
        let text = try await second.text(onPage: 0, lane: .interactive)
        #expect(text.string == "Second file")
        #expect(second.renderTile(HayroDocument.Tile(pageIndex: 0, scale: 1, origin: .zero, width: 64, height: 64,
                                                      night: false)) != nil)
    }

    @Test func textIsKeptForRecentPagesButNotForSearch() async throws {
        let document = try HayroDocument(data: TestPDF.text(pages: Array(repeating: "x", count: 30)))
        #expect(document.textIfLoaded(onPage: 0) == nil)
        let text = try await document.text(onPage: 0, lane: .interactive)
        #expect(document.textIfLoaded(onPage: 0) === text)
        _ = try await document.text(onPage: 1, lane: .search)
        #expect(document.textIfLoaded(onPage: 1) == nil)

        for page in 1...HayroDocument.textCacheLimit {
            _ = try await document.text(onPage: page, lane: .interactive)
        }
        #expect(document.textIfLoaded(onPage: 0) == nil, "the least recently used page goes first")
        #expect(document.textIfLoaded(onPage: HayroDocument.textCacheLimit) != nil)
        #expect(try document.textSync(onPage: 29).string == "x")

        await #expect(throws: HayroDocument.CoreError(code: -5)) { try await document.text(onPage: 30, lane: .interactive) }
    }

    @Test func trimDropsCachedTextAndKeepsWorking() async throws {
        let document = try HayroDocument(data: TestPDF.sample())
        let before = try await document.text(onPage: 2, lane: .interactive)
        document.trim()
        #expect(document.textIfLoaded(onPage: 2) == nil)
        let after = try await document.text(onPage: 2, lane: .interactive)
        #expect(after.string == before.string)
        #expect(await document.thumbnail(page: 2, fitting: CGSize(width: 100, height: 100), scale: 1, inverted: true) != nil)
    }

    @Test func cancelledThumbnailIsNil() async throws {
        let document = try HayroDocument(data: TestPDF.sample())
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await document.thumbnail(page: 0, fitting: CGSize(width: 100, height: 100), scale: 2, inverted: false)
        }
        #expect(await task.value == nil)
    }

    @Test func thumbnailFitsThePage() async throws {
        let document = try HayroDocument(data: TestPDF.sample())
        let image = try #require(await document.thumbnail(page: 0, fitting: CGSize(width: 100, height: 100),
                                                         scale: 2, inverted: false))
        // 612 x 792 fitted into 100 x 100 points: 77.27 x 100, at 2 pixels per point.
        let cg = try #require(TestPDF.cgImage(image))
        #expect(cg.width == 155 && cg.height == 200)
        #if os(macOS)
        #expect(abs(image.size.width - 77.27) < 0.01 && abs(image.size.height - 100) < 0.01)
        #else
        // UIImage sizes come from whole pixels.
        #expect(image.size == CGSize(width: 77.5, height: 100) && image.scale == 2)
        #endif
    }
}

/// PDFs for the tests: the bundled sample, and small files written by hand.
nonisolated enum TestPDF {
    static func sample() throws -> Data {
        try Data(contentsOf: Bundle(for: BundleToken.self).url(forResource: "sample", withExtension: "pdf")!)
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

    /// One page drawn by CoreGraphics, encrypted with the given passwords.
    static func encrypted(user: String?, owner: String, allowsCopying: Bool = true) throws -> Data {
        let data = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: data as CFMutableData))
        var box = CGRect(x: 0, y: 0, width: 300, height: 200)
        var info: [CFString: Any] = [kCGPDFContextOwnerPassword: owner, kCGPDFContextAllowsCopying: allowsCopying]
        if let user { info[kCGPDFContextUserPassword] = user }
        let context = try #require(CGContext(consumer: consumer, mediaBox: &box, info as CFDictionary))
        context.beginPDFPage(nil)
        let font = CTFontCreateWithName("Helvetica" as CFString, 24, nil)
        let line = CTLineCreateWithAttributedString(
            NSAttributedString(string: "Encrypted", attributes: [kCTFontAttributeName as NSAttributedString.Key: font]))
        context.textPosition = CGPoint(x: 40, y: 100)
        CTLineDraw(line, context)
        context.endPDFPage()
        context.closePDF()
        return data as Data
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

    static func cgImage(_ image: PlatformImage) -> CGImage? {
        #if os(macOS)
        image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        #else
        image.cgImage
        #endif
    }
}
