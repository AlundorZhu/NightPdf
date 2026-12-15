//
//  DocumentLayoutTests.swift
//  NightPdfTests
//

import CoreGraphics
import Testing
@testable import NightPdf

/// Our page placement: 6 pt above the first page, 12 pt between pages, 6 pt
/// below the last, narrower pages centred, and a book's cover centred above
/// its spreads.
nonisolated struct DocumentLayoutTests {
    private static let letter = CGSize(width: 612, height: 792)
    private static let landscape = CGSize(width: 792, height: 612)

    @Test func continuousStacksPagesWithEvenGaps() throws {
        let layout = DocumentLayout(pageSizes: Array(repeating: Self.letter, count: 9), mode: .continuous)
        #expect(layout.frames.map(\.minY) == [6, 810, 1614, 2418, 3222, 4026, 4830, 5634, 6438])
        #expect(layout.frames.allSatisfy { $0.minX == 0 && $0.size == Self.letter })
        #expect(layout.size == CGSize(width: 612, height: 7236))
        #expect(layout.rows.count == 9)
        #expect(layout.rows.map(\.pages) == (0..<9).map { $0..<($0 + 1) })
        let fit = try #require(layout.fitScale(viewportWidth: 393))
        #expect(abs(fit - 0.6422) < 0.0001)
    }

    @Test func narrowerPagesAreCentred() {
        let layout = DocumentLayout(pageSizes: [Self.letter, Self.landscape, Self.letter], mode: .continuous)
        #expect(layout.size.width == 792)
        #expect(layout.frames[0] == CGRect(x: 90, y: 6, width: 612, height: 792))
        #expect(layout.frames[1] == CGRect(x: 0, y: 810, width: 792, height: 612))
        #expect(layout.frames[2] == CGRect(x: 90, y: 1434, width: 612, height: 792))
        #expect(layout.size.height == 2232)
    }

    /// Pages 0, 1, 3, 4 portrait, page 2 landscape: each page centred in its
    /// column, the cover across both.
    @Test func twoUpIsABookWithTheCoverCentred() {
        let sizes = [Self.letter, Self.letter, Self.landscape, Self.letter, Self.letter]
        let layout = DocumentLayout(pageSizes: sizes, mode: .twoUp)
        #expect(layout.rows.map(\.pages) == [0..<1, 1..<3, 3..<5])
        #expect(layout.rows.map(\.y) == [6, 810, 1614])
        #expect(layout.rows.map(\.height) == [792, 792, 792])
        #expect(layout.size == CGSize(width: 1584, height: 2412))
        #expect(layout.frames.map(\.minX) == [486, 90, 792, 90, 882])
        #expect(layout.frames.map(\.minY) == [6, 810, 810, 1614, 1614], "rows are top-aligned")
        #expect((0..<5).map { layout.row(ofPage: $0) } == [0, 1, 1, 2, 2])
        #expect(layout.row(ofPage: 5) == nil)
    }

    @Test func twoUpPutsALoneLastPageOnTheLeft() {
        let layout = DocumentLayout(pageSizes: Array(repeating: Self.letter, count: 4), mode: .twoUp)
        #expect(layout.rows.map(\.pages) == [0..<1, 1..<3, 3..<4])
        #expect(layout.frames[0].minX == 306)
        #expect(layout.frames[3] == CGRect(x: 0, y: 1614, width: 612, height: 792))
        #expect(layout.fitScale(viewportWidth: 1224) == 1)
    }

    @Test func singleIsOnePageWithMargins() throws {
        let layout = DocumentLayout(pageSizes: [Self.landscape], mode: .single)
        #expect(layout.frames == [CGRect(x: 0, y: 6, width: 792, height: 612)])
        #expect(layout.size == CGSize(width: 792, height: 624))
        let fit = try #require(layout.fitWholeScale(page: 0, viewport: CGSize(width: 393, height: 700)))
        #expect(fit == 393.0 / 792)
        #expect(layout.fitWholeScale(page: 0, viewport: CGSize(width: 2000, height: 306)) == 0.5)
    }

    @Test func pageIndexInGapsAndBesidePages() {
        let layout = DocumentLayout(pageSizes: [Self.letter, Self.landscape, Self.letter], mode: .continuous)
        // Page 0 spans y 6…798, page 1 810…1422, at x 90…702 and 0…792.
        #expect(layout.pageIndex(at: CGPoint(x: 300, y: 400), nearest: false) == 0)
        #expect(layout.pageIndex(at: CGPoint(x: 300, y: 1000), nearest: false) == 1)
        #expect(layout.pageIndex(at: CGPoint(x: 300, y: 800), nearest: false) == nil, "in the gap")
        #expect(layout.pageIndex(at: CGPoint(x: 300, y: 800), nearest: true) == 0)
        #expect(layout.pageIndex(at: CGPoint(x: 300, y: 804), nearest: true) == 0, "halfway: the earlier page")
        #expect(layout.pageIndex(at: CGPoint(x: 300, y: 806), nearest: true) == 1)
        #expect(layout.pageIndex(at: CGPoint(x: 40, y: 400), nearest: false) == nil, "beside a narrow page")
        #expect(layout.pageIndex(at: CGPoint(x: 40, y: 400), nearest: true) == 0)
        #expect(layout.pageIndex(at: CGPoint(x: 300, y: 0), nearest: false) == nil)
        #expect(layout.pageIndex(at: CGPoint(x: 300, y: 0), nearest: true) == 0)
        #expect(layout.pageIndex(at: CGPoint(x: 300, y: 99_999), nearest: true) == 2)
        #expect(layout.pageIndex(at: CGPoint(x: CGFloat.nan, y: 10), nearest: true) == nil)
    }

    @Test func pageIndexInTwoUpRows() {
        let sizes = [Self.letter, Self.letter, Self.landscape, Self.letter, Self.letter]
        let layout = DocumentLayout(pageSizes: sizes, mode: .twoUp)
        #expect(layout.pageIndex(at: CGPoint(x: 600, y: 100), nearest: false) == 0)
        #expect(layout.pageIndex(at: CGPoint(x: 100, y: 100), nearest: false) == nil, "left of the cover")
        #expect(layout.pageIndex(at: CGPoint(x: 100, y: 100), nearest: true) == 0)
        #expect(layout.pageIndex(at: CGPoint(x: 300, y: 1000), nearest: false) == 1)
        #expect(layout.pageIndex(at: CGPoint(x: 1000, y: 1000), nearest: false) == 2)
        // Below the landscape page (810…1422) but inside its row (810…1602).
        #expect(layout.pageIndex(at: CGPoint(x: 1000, y: 1500), nearest: false) == nil)
        #expect(layout.pageIndex(at: CGPoint(x: 1000, y: 1500), nearest: true) == 2)
        #expect(layout.pageIndex(at: CGPoint(x: 740, y: 1000), nearest: true) == 1, "between the pages: the closer one")
    }

    @Test func rowsIntersectingARect() {
        let layout = DocumentLayout(pageSizes: Array(repeating: Self.letter, count: 9), mode: .continuous)
        #expect(layout.rows(intersecting: CGRect(x: 0, y: 0, width: 612, height: 100)) == 0..<1)
        #expect(layout.rows(intersecting: CGRect(x: 0, y: 700, width: 612, height: 200)) == 0..<2)
        #expect(layout.rows(intersecting: CGRect(x: 0, y: 799, width: 612, height: 10)).isEmpty, "only a gap")
        #expect(layout.rows(intersecting: CGRect(x: 0, y: 0, width: 612, height: 99_999)) == 0..<9)
        #expect(layout.rows(intersecting: CGRect(x: 0, y: 8000, width: 612, height: 100)).isEmpty)
        #expect(layout.rows(intersecting: .null).isEmpty)
    }

    @Test func currentPageIsTheLargestVisibleArea() {
        let layout = DocumentLayout(pageSizes: Array(repeating: Self.letter, count: 9), mode: .continuous)
        #expect(layout.currentPage(visible: CGRect(x: 0, y: 0, width: 612, height: 600), scrolledToEnd: false) == 0)
        #expect(layout.currentPage(visible: CGRect(x: 0, y: 700, width: 612, height: 400), scrolledToEnd: false) == 1)
        // 100 pt of page 0 (698…798) and 100 pt of page 1 (810…910).
        #expect(layout.currentPage(visible: CGRect(x: 0, y: 698, width: 612, height: 212), scrolledToEnd: false) == 0,
                "a tie goes to the earlier page")
        #expect(layout.currentPage(visible: CGRect(x: 0, y: 799, width: 612, height: 10), scrolledToEnd: false) == 0,
                "only a gap visible: the nearest page")
    }

    @Test func currentPageAtTheEndIsTheLastPage() {
        // A short last page never has the largest area.
        let sizes = [Self.letter, Self.letter, Self.letter, CGSize(width: 612, height: 200)]
        let layout = DocumentLayout(pageSizes: sizes, mode: .continuous)
        let bottom = CGRect(x: 0, y: layout.size.height - 700, width: 612, height: 700)
        #expect(layout.currentPage(visible: bottom, scrolledToEnd: false) == 2)
        #expect(layout.currentPage(visible: bottom, scrolledToEnd: true) == 3)
    }

    @Test func currentPageInTwoUpIsTheRowsFirstPage() {
        let layout = DocumentLayout(pageSizes: Array(repeating: Self.letter, count: 9), mode: .twoUp)
        #expect(layout.rows.map(\.pages) == [0..<1, 1..<3, 3..<5, 5..<7, 7..<9])
        // Mostly the right page of row 1.
        #expect(layout.currentPage(visible: CGRect(x: 700, y: 820, width: 500, height: 600), scrolledToEnd: false) == 1)
        // A little of row 1, most of row 2.
        #expect(layout.currentPage(visible: CGRect(x: 0, y: 1500, width: 1224, height: 700), scrolledToEnd: false) == 3)
        #expect(layout.currentPage(visible: CGRect(x: 0, y: 3000, width: 1224, height: 700), scrolledToEnd: true) == 7)
        // The whole cover (792 pt high) and 490 pt of the pair below it,
        // which has the larger area: the cover still fills more of the view.
        #expect(layout.currentPage(visible: CGRect(x: 0, y: 0, width: 1224, height: 1300), scrolledToEnd: false) == 0)
        #expect(layout.currentPage(visible: CGRect(x: 0, y: 300, width: 1224, height: 1300), scrolledToEnd: false) == 1)
    }

    @Test func nothingToLayOutGivesNilNotNaN() {
        let empty = DocumentLayout(pageSizes: [], mode: .continuous)
        #expect(empty.frames.isEmpty && empty.rows.isEmpty)
        #expect(empty.size == .zero)
        #expect(empty.fitScale(viewportWidth: 393) == nil)
        #expect(empty.fitWholeScale(page: 0, viewport: CGSize(width: 393, height: 700)) == nil)
        #expect(empty.pageIndex(at: .zero, nearest: true) == nil)
        #expect(empty.rows(intersecting: CGRect(x: 0, y: 0, width: 10, height: 10)).isEmpty)
        #expect(empty.currentPage(visible: CGRect(x: 0, y: 0, width: 10, height: 10), scrolledToEnd: true) == 0)
        #expect(DocumentLayout(pageSizes: [], mode: .twoUp).size == .zero)

        let layout = DocumentLayout(pageSizes: [Self.letter], mode: .continuous)
        #expect(layout.fitScale(viewportWidth: 0) == nil)
        #expect(layout.fitScale(viewportWidth: .nan) == nil)
        #expect(layout.fitWholeScale(page: 0, viewport: .zero) == nil)
        #expect(layout.fitWholeScale(page: 1, viewport: CGSize(width: 100, height: 100)) == nil)

        let zero = DocumentLayout(pageSizes: [.zero, CGSize(width: CGFloat.nan, height: -5)], mode: .continuous)
        #expect(zero.fitScale(viewportWidth: 393) == nil)
        #expect(zero.fitWholeScale(page: 0, viewport: CGSize(width: 393, height: 700)) == nil)
        #expect(zero.frames.allSatisfy { $0.minX.isFinite && $0.minY.isFinite && $0.size == .zero })
    }
}
