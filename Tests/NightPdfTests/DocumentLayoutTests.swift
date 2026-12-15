//
//  DocumentLayoutTests.swift
//  NightPdfTests
//

import CoreGraphics
import Testing
@testable import NightPdf

/// Our page placement: 6 pt above the first page, 12 pt between pages, 6 pt
/// below the last, a page's length of padding before and after, and
/// narrower pages centred; the horizontal layout the same, turned on its
/// side.
nonisolated struct DocumentLayoutTests {
    private static let letter = CGSize(width: 612, height: 792)
    private static let landscape = CGSize(width: 792, height: 612)

    @Test func continuousStacksPagesWithEvenGaps() throws {
        let layout = DocumentLayout(pageSizes: Array(repeating: Self.letter, count: 9), mode: .continuous)
        #expect(layout.frames.map(\.minY) == [798, 1602, 2406, 3210, 4014, 4818, 5622, 6426, 7230])
        #expect(layout.frames.allSatisfy { $0.minX == 0 && $0.size == Self.letter })
        #expect(layout.span == 792...8028)
        #expect(layout.size == CGSize(width: 612, height: 8820))
        #expect(layout.rows.count == 9)
        #expect(layout.rows.map(\.pages) == (0..<9).map { $0..<($0 + 1) })
        let fit = try #require(layout.fitScale(viewport: CGSize(width: 393, height: 0)))
        #expect(abs(fit - 0.6422) < 0.0001)
    }

    @Test func narrowerPagesAreCentred() {
        let layout = DocumentLayout(pageSizes: [Self.letter, Self.landscape, Self.letter], mode: .continuous)
        #expect(layout.size.width == 792)
        #expect(layout.frames[0] == CGRect(x: 90, y: 798, width: 612, height: 792))
        #expect(layout.frames[1] == CGRect(x: 0, y: 1602, width: 792, height: 612))
        #expect(layout.frames[2] == CGRect(x: 90, y: 2226, width: 612, height: 792))
        #expect(layout.size.height == 3816)
    }

    @Test func horizontalIsARowThatFitsEveryPageWhole() throws {
        let layout = DocumentLayout(pageSizes: [Self.letter, Self.landscape, Self.letter], mode: .horizontal)
        #expect(layout.frames == [CGRect(x: 618, y: 0, width: 612, height: 792),
                                  CGRect(x: 1242, y: 90, width: 792, height: 612),
                                  CGRect(x: 2046, y: 0, width: 612, height: 792)])
        #expect(layout.span == 612...2664)
        #expect(layout.size == CGSize(width: 3276, height: 792))
        #expect(layout.rows.map(\.y) == [618, 1242, 2046])
        #expect(layout.fitScale(viewport: CGSize(width: 393, height: 700)) == 393.0 / 792)
        #expect(layout.fitScale(viewport: CGSize(width: 2000, height: 396)) == 0.5)
        #expect(layout.pageIndex(at: CGPoint(x: 1234, y: 50), nearest: true) == 0, "nearer the first page's end")
        #expect(layout.pageIndex(at: CGPoint(x: 1300, y: 50), nearest: false) == nil, "above a shorter page")
        #expect(layout.pageIndex(at: CGPoint(x: 1300, y: 300), nearest: false) == 1)
        #expect(layout.rows(intersecting: CGRect(x: 1600, y: -500, width: 500, height: 10)) == 1..<3)
        #expect(layout.currentPage(visible: CGRect(x: 1012, y: 0, width: 700, height: 792), scrolledToEnd: false) == 1)
        #expect(layout.fitScale(viewport: CGSize(width: 393, height: 0)) == nil)
    }

    @Test func pageIndexInGapsAndBesidePages() {
        let layout = DocumentLayout(pageSizes: [Self.letter, Self.landscape, Self.letter], mode: .continuous)
        // Page 0 spans y 798…1590, page 1 1602…2214, at x 90…702 and 0…792.
        #expect(layout.pageIndex(at: CGPoint(x: 300, y: 1192), nearest: false) == 0)
        #expect(layout.pageIndex(at: CGPoint(x: 300, y: 1792), nearest: false) == 1)
        #expect(layout.pageIndex(at: CGPoint(x: 300, y: 1592), nearest: false) == nil, "in the gap")
        #expect(layout.pageIndex(at: CGPoint(x: 300, y: 1592), nearest: true) == 0)
        #expect(layout.pageIndex(at: CGPoint(x: 300, y: 1596), nearest: true) == 0, "halfway: the earlier page")
        #expect(layout.pageIndex(at: CGPoint(x: 300, y: 1598), nearest: true) == 1)
        #expect(layout.pageIndex(at: CGPoint(x: 40, y: 1192), nearest: false) == nil, "beside a narrow page")
        #expect(layout.pageIndex(at: CGPoint(x: 40, y: 1192), nearest: true) == 0)
        #expect(layout.pageIndex(at: CGPoint(x: 300, y: 0), nearest: false) == nil)
        #expect(layout.pageIndex(at: CGPoint(x: 300, y: 0), nearest: true) == 0)
        #expect(layout.pageIndex(at: CGPoint(x: 300, y: 99_999), nearest: true) == 2)
        #expect(layout.pageIndex(at: CGPoint(x: CGFloat.nan, y: 10), nearest: true) == nil)
    }

    @Test func rowsIntersectingARect() {
        let layout = DocumentLayout(pageSizes: Array(repeating: Self.letter, count: 9), mode: .continuous)
        #expect(layout.rows(intersecting: CGRect(x: 0, y: 792, width: 612, height: 100)) == 0..<1)
        #expect(layout.rows(intersecting: CGRect(x: 0, y: 1492, width: 612, height: 200)) == 0..<2)
        #expect(layout.rows(intersecting: CGRect(x: 0, y: 1591, width: 612, height: 10)).isEmpty, "only a gap")
        #expect(layout.rows(intersecting: CGRect(x: 0, y: 0, width: 612, height: 99_999)) == 0..<9)
        #expect(layout.rows(intersecting: CGRect(x: 0, y: 0, width: 612, height: 792)).isEmpty, "only padding")
        #expect(layout.rows(intersecting: CGRect(x: 0, y: 8792, width: 612, height: 100)).isEmpty)
        #expect(layout.rows(intersecting: .null).isEmpty)
    }

    @Test func currentPageIsTheLargestVisibleArea() {
        let layout = DocumentLayout(pageSizes: Array(repeating: Self.letter, count: 9), mode: .continuous)
        #expect(layout.currentPage(visible: CGRect(x: 0, y: 792, width: 612, height: 600), scrolledToEnd: false) == 0)
        #expect(layout.currentPage(visible: CGRect(x: 0, y: 1492, width: 612, height: 400), scrolledToEnd: false) == 1)
        // 100 pt of page 0 (1490…1590) and 100 pt of page 1 (1602…1702).
        #expect(layout.currentPage(visible: CGRect(x: 0, y: 1490, width: 612, height: 212), scrolledToEnd: false) == 0,
                "a tie goes to the earlier page")
        #expect(layout.currentPage(visible: CGRect(x: 0, y: 1591, width: 612, height: 10), scrolledToEnd: false) == 0,
                "only a gap visible: the nearest page")
        #expect(layout.currentPage(visible: CGRect(x: 0, y: 8100, width: 612, height: 600), scrolledToEnd: false) == 8,
                "only padding visible: the nearest page")
    }

    @Test func currentPageAtTheEndIsTheLastPage() {
        // With its end at the end of the view, a short last page doesn't
        // have the largest area. The padding after it is as long as it.
        let sizes = [Self.letter, Self.letter, Self.letter, CGSize(width: 612, height: 200)]
        let layout = DocumentLayout(pageSizes: sizes, mode: .continuous)
        #expect(layout.span == 792...(layout.size.height - 200))
        let bottom = CGRect(x: 0, y: layout.span.upperBound - 700, width: 612, height: 700)
        #expect(layout.currentPage(visible: bottom, scrolledToEnd: false) == 2)
        #expect(layout.currentPage(visible: bottom, scrolledToEnd: true) == 3)
    }

    @Test func nothingToLayOutGivesNilNotNaN() {
        let empty = DocumentLayout(pageSizes: [], mode: .continuous)
        #expect(empty.frames.isEmpty && empty.rows.isEmpty)
        #expect(empty.size == .zero)
        #expect(empty.fitScale(viewport: CGSize(width: 393, height: 700)) == nil)
        #expect(DocumentLayout(pageSizes: [], mode: .horizontal).fitScale(viewport: CGSize(width: 393, height: 700)) == nil)
        #expect(empty.pageIndex(at: .zero, nearest: true) == nil)
        #expect(empty.rows(intersecting: CGRect(x: 0, y: 0, width: 10, height: 10)).isEmpty)
        #expect(empty.currentPage(visible: CGRect(x: 0, y: 0, width: 10, height: 10), scrolledToEnd: true) == 0)

        let layout = DocumentLayout(pageSizes: [Self.letter], mode: .continuous)
        #expect(layout.fitScale(viewport: CGSize(width: 0, height: 700)) == nil)
        #expect(layout.fitScale(viewport: CGSize(width: CGFloat.nan, height: 700)) == nil)

        let zero = DocumentLayout(pageSizes: [.zero, CGSize(width: CGFloat.nan, height: -5)], mode: .continuous)
        #expect(zero.fitScale(viewport: CGSize(width: 393, height: 700)) == nil)
        let zeroRow = DocumentLayout(pageSizes: [.zero, CGSize(width: CGFloat.nan, height: -5)], mode: .horizontal)
        #expect(zeroRow.fitScale(viewport: CGSize(width: 393, height: 700)) == nil)
        #expect(zero.frames.allSatisfy { $0.minX.isFinite && $0.minY.isFinite && $0.size == .zero })
    }
}
