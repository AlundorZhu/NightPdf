//
//  DocumentLayout.swift
//  NightPdf
//

import CoreGraphics

/// Where every page sits in the document, in display points at scale 1.
/// The views scale the whole document by their zoom.
///
/// Continuous: one column as wide as the widest page, pages centred, 6 pt
/// above the first page, 12 pt between pages, 6 pt below the last. Two-up is a
/// book: the cover alone and centred, then [1, 2], [3, 4] … each page centred
/// in its column, rows top-aligned. Single: one page, for paged layouts.
nonisolated struct DocumentLayout: Sendable {
    enum Mode: Sendable { case continuous, twoUp, single }

    static let topMargin: CGFloat = 6, gap: CGFloat = 12, bottomMargin: CGFloat = 6

    struct Row: Equatable, Sendable {
        var y: CGFloat
        var height: CGFloat
        var pages: Range<Int>
    }

    let mode: Mode
    /// Page frames in document points, y down.
    let frames: [CGRect]
    /// Top to bottom; together they hold every page once, in order.
    let rows: [Row]
    let size: CGSize
    private let rowOfPage: [Int]

    /// `.single` is meant for one page; given more, they all share one row at
    /// the same spot.
    init(pageSizes: [CGSize], mode: Mode) {
        self.mode = mode
        let sizes = pageSizes.map { size in
            CGSize(width: size.width.isFinite ? max(size.width, 0) : 0,
                   height: size.height.isFinite ? max(size.height, 0) : 0)
        }
        let columnWidth = sizes.map(\.width).max() ?? 0

        var groups: [Range<Int>] = []
        switch mode {
        case .continuous:
            groups = sizes.indices.map { $0..<($0 + 1) }
        case .twoUp:
            if !sizes.isEmpty { groups.append(0..<1) }
            var first = 1
            while first < sizes.count {
                let end = min(first + 2, sizes.count)
                groups.append(first..<end)
                first = end
            }
        case .single:
            if !sizes.isEmpty { groups.append(sizes.indices) }
        }

        var frames = [CGRect](repeating: .zero, count: sizes.count)
        var rows: [Row] = []
        var rowOfPage = [Int](repeating: 0, count: sizes.count)
        var y = Self.topMargin
        for pages in groups {
            let height = pages.map { sizes[$0].height }.max() ?? 0
            for (column, index) in pages.enumerated() {
                let page = sizes[index]
                let x: CGFloat
                switch mode {
                case .twoUp where index == 0:
                    x = columnWidth - page.width / 2
                case .twoUp:
                    x = CGFloat(column) * columnWidth + (columnWidth - page.width) / 2
                case .continuous, .single:
                    x = (columnWidth - page.width) / 2
                }
                frames[index] = CGRect(x: x, y: y, width: page.width, height: page.height)
                rowOfPage[index] = rows.count
            }
            rows.append(Row(y: y, height: height, pages: pages))
            y += height + Self.gap
        }

        self.frames = frames
        self.rows = rows
        self.rowOfPage = rowOfPage
        let width = mode == .twoUp ? 2 * columnWidth : columnWidth
        size = rows.last.map { CGSize(width: width, height: $0.y + $0.height + Self.bottomMargin) } ?? .zero
    }

    /// The zoom at which the document fills the viewport's width; nil when
    /// there is nothing to fit.
    func fitScale(viewportWidth: CGFloat) -> CGFloat? {
        guard viewportWidth.isFinite, viewportWidth > 0, size.width > 0 else { return nil }
        return viewportWidth / size.width
    }

    /// The zoom at which the whole page fits the viewport (paged layouts).
    func fitWholeScale(page: Int, viewport: CGSize) -> CGFloat? {
        guard frames.indices.contains(page), viewport.width.isFinite, viewport.height.isFinite,
              viewport.width > 0, viewport.height > 0 else { return nil }
        let frame = frames[page]
        guard frame.width > 0, frame.height > 0 else { return nil }
        return min(viewport.width / frame.width, viewport.height / frame.height)
    }

    func row(ofPage page: Int) -> Int? {
        rowOfPage.indices.contains(page) ? rowOfPage[page] : nil
    }

    /// The page under a document point. With `nearest`, a point in a gap or
    /// beside the pages gives the closest page (ties go to the earlier one).
    func pageIndex(at point: CGPoint, nearest: Bool) -> Int? {
        guard !rows.isEmpty, point.x.isFinite, point.y.isFinite else { return nil }
        // First row whose bottom is at or below the point.
        let candidate = firstRow { $0.y + $0.height >= point.y }
        if !nearest {
            guard candidate < rows.count, rows[candidate].y <= point.y else { return nil }
            return rows[candidate].pages.first { frames[$0].contains(point) }
        }
        var row = min(candidate, rows.count - 1)
        if row > 0, rows[row].y > point.y,
           point.y - (rows[row - 1].y + rows[row - 1].height) <= rows[row].y - point.y {
            row -= 1
        }
        var best: (page: Int, distance: CGFloat)?
        for page in rows[row].pages {
            let distance = Self.distance(from: point, to: frames[page])
            if best == nil || distance < best!.distance { best = (page, distance) }
        }
        return best?.page
    }

    /// Rows that overlap `rect` vertically.
    func rows(intersecting rect: CGRect) -> Range<Int> {
        guard !rect.isNull, rect.minY.isFinite, rect.maxY.isFinite else { return 0..<0 }
        let lower = firstRow { $0.y + $0.height > rect.minY }
        let upper = firstRow { $0.y >= rect.maxY }
        return lower..<max(lower, upper)
    }

    /// The page the reader is on: the one with the largest area inside
    /// `visible` (ties go to the earlier page), or the last one when the
    /// content is scrolled to the very end. Two-up compares rows by how much
    /// of the view's height they fill (a cover alone on its row has half a
    /// pair's area) and reports the row's first page.
    func currentPage(visible: CGRect, scrolledToEnd: Bool) -> Int {
        guard let lastRow = rows.last else { return 0 }
        if scrolledToEnd {
            return mode == .twoUp ? lastRow.pages.lowerBound : lastRow.pages.upperBound - 1
        }
        guard visible.width.isFinite, visible.height.isFinite, !visible.isNull else { return 0 }
        var best: (page: Int, amount: CGFloat)?
        for row in rows(intersecting: visible) {
            if mode == .twoUp {
                let shown = rows[row].pages.contains { Self.area(frames[$0].intersection(visible)) > 0 }
                let height = min(rows[row].y + rows[row].height, visible.maxY) - max(rows[row].y, visible.minY)
                if shown, best == nil || height > best!.amount { best = (rows[row].pages.lowerBound, height) }
            } else {
                for page in rows[row].pages {
                    let area = Self.area(frames[page].intersection(visible))
                    if area > 0, best == nil || area > best!.amount { best = (page, area) }
                }
            }
        }
        if let best { return best.page }
        let nearest = pageIndex(at: CGPoint(x: visible.midX, y: visible.midY), nearest: true) ?? 0
        return mode == .twoUp ? rows[rowOfPage[nearest]].pages.lowerBound : nearest
    }

    /// Index of the first row for which `isPast` holds (rows are sorted, and
    /// `isPast` turns true once and stays true), or `rows.count`.
    private func firstRow(where isPast: (Row) -> Bool) -> Int {
        var low = 0, high = rows.count
        while low < high {
            let mid = (low + high) / 2
            if isPast(rows[mid]) { high = mid } else { low = mid + 1 }
        }
        return low
    }

    private static func area(_ rect: CGRect) -> CGFloat {
        rect.isNull ? 0 : rect.width * rect.height
    }

    private static func distance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return (dx * dx + dy * dy).squareRoot()
    }
}
