//
//  ParityTests.swift
//  NightPdfTests
//

import Foundation
import PDFKit
import Testing
@testable import NightPdf

/// PDFKit as the oracle: the Rust core must read the bundled sample as PDFKit
/// does, so search, links and contents behave as they did. (large.pdf's text
/// parity is a Rust test, `large_parity`: the file is generated, gitignored and
/// out of reach of the sandboxed Mac test host.)
@Suite(.timeLimit(.minutes(1)))
nonisolated struct ParityTests {
    private let data: Data
    private let document: HayroDocument
    private let reference: PDFDocument

    init() throws {
        data = try TestPDF.sample()
        document = try HayroDocument(data: data)
        reference = try #require(PDFDocument(data: data))
    }

    /// Page 0 is left out: PDFKit scrambles its table of contents
    /// ("1.1 1.2 Background"), hayro keeps reading order.
    @Test(arguments: 1...8) func pageStringIsPDFKits(page: Int) async throws {
        let text = try await document.text(onPage: page, lane: .interactive)
        let expected = try #require(reference.page(at: page)?.string)
        #expect(text.string as String == expected)
    }

    @Test func linksGoWherePDFKitsGo() throws {
        var count = 0
        for index in 0..<reference.pageCount {
            let page = try #require(reference.page(at: index))
            let expected = page.annotations.filter { $0.type == "Link" }
            let links = document.links(onPage: index)
            #expect(links.count == expected.count, "page \(index)")
            count += links.count
            for (link, annotation) in zip(links, expected) {
                let bounds = annotation.bounds
                #expect(abs(link.rect.minX - bounds.minX) <= 0.5 && abs(link.rect.minY - bounds.minY) <= 0.5
                        && abs(link.rect.maxX - bounds.maxX) <= 0.5 && abs(link.rect.maxY - bounds.maxY) <= 0.5,
                        "page \(index): \(link.rect) vs \(bounds)")
                if let url = (annotation.action as? PDFActionURL)?.url ?? annotation.url {
                    #expect(link.action == .url(url))
                } else {
                    let destination = try #require(annotation.destination
                                                   ?? (annotation.action as? PDFActionGoTo)?.destination)
                    try expect(link.action, goesTo: destination)
                }
            }
        }
        #expect(count == 16)
    }

    @Test func outlineIsPDFKits() throws {
        var expected: [(String, PDFDestination?)] = []
        func walk(_ item: PDFOutline) {
            for index in 0..<item.numberOfChildren {
                guard let child = item.child(at: index) else { continue }
                expected.append((child.label ?? "Untitled",
                                 child.destination ?? (child.action as? PDFActionGoTo)?.destination))
                walk(child)
            }
        }
        walk(try #require(reference.outlineRoot))

        func flat(_ nodes: [HayroDocument.OutlineNode]) -> [HayroDocument.OutlineNode] {
            nodes.flatMap { [$0] + flat($0.children ?? []) }
        }
        let nodes = flat(document.outline)
        #expect(nodes.map(\.title) == expected.map(\.0))
        #expect(nodes.count == 7)
        for (node, (_, destination)) in zip(nodes, expected) {
            let destination = try #require(destination)
            let pageIndex = try #require(destination.page.map(reference.index(for:)))
            #expect(document.outlinePageIndices[node.id] == pageIndex, "\(node.title)")
            try expect(node.destination.map(LinkAction.goTo) ?? .unsupported, goesTo: destination)
        }
    }

    /// Today's search engine (NSString, case and diacritic insensitive, not
    /// overlapping) over hayro's text finds what PDFKit finds.
    @Test(arguments: ["lorem ipsum", "Pellentesque", "e"])
    func searchCountsArePDFKits(query: String) async throws {
        var count = 0
        var pdfKitPageCount = 0
        for index in 0..<document.pageCount {
            let text = try await document.text(onPage: index, lane: .search).string
            count += Self.matches(of: query, in: text)
            pdfKitPageCount += Self.matches(of: query, in: try #require(reference.page(at: index)?.string) as NSString)
        }
        let found = reference.findString(query, withOptions: [.caseInsensitive, .diacriticInsensitive])
        #expect(count == found.count)
        #expect(count == pdfKitPageCount)
    }

    private static func matches(of query: String, in text: NSString) -> Int {
        var count = 0
        var remaining = NSRange(location: 0, length: text.length)
        while true {
            let found = text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive], range: remaining)
            if found.location == NSNotFound { return count }
            count += 1
            remaining = NSRange(location: NSMaxRange(found), length: text.length - NSMaxRange(found))
        }
    }

    /// Same page, and the same point within half a point (PDFKit reports an
    /// unspecified coordinate as FLT_MAX; we as nil).
    private func expect(_ action: LinkAction, goesTo destination: PDFDestination) throws {
        guard case .goTo(let target) = action else {
            Issue.record("\(action) is not a page jump")
            return
        }
        let page = try #require(destination.page)
        #expect(target.pageIndex == reference.index(for: page))
        let unspecified = CGFloat(kPDFDestinationUnspecifiedValue)
        for (ours, theirs) in [(target.left, destination.point.x), (target.top, destination.point.y)] {
            if theirs == unspecified {
                #expect(ours == nil)
            } else {
                let ours = try #require(ours)
                #expect(abs(ours - theirs) <= 0.5, "\(ours) vs \(theirs)")
            }
        }
    }
}
