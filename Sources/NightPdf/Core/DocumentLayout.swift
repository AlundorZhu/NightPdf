//
//  DocumentLayout.swift
//  NightPdf
//

import CoreGraphics

/// Where every page sits in the document, in display points at scale 1.
/// The views scale the whole document by their zoom.
///
/// Continuous: one column as wide as the widest page, pages centred, 6 pt
/// above the first page, 12 pt between pages, 6 pt below the last, and
/// blank padding before and after (`span` is what lies between): as long as
/// the first page before it, as long as the last after it, so either can be
/// scrolled into the middle of the view. Horizontal: that column turned on
/// its side, one row as tall as the tallest page, left to right.
///
/// Both are worked out, and read, in column coordinates: `column(_:)` swaps
/// x and y in the horizontal layout (and back), so the pages run along y
/// there; `rows` are in them.
nonisolated struct DocumentLayout: Sendable {
    enum Mode: Sendable { case continuous, horizontal }

    static let topMargin: CGFloat = 6, gap: CGFloat = 12, bottomMargin: CGFloat = 6

    struct Row: Equatable, Sendable {
        var y: CGFloat
        var height: CGFloat
        var pages: Range<Int>
    }

    let mode: Mode
    /// Page frames in document points, y down.
    let frames: [CGRect]
    /// In the pages' order; together they hold every page once.
    let rows: [Row]
    let span: ClosedRange<CGFloat>
    let size: CGSize

    init(pageSizes: [CGSize], mode: Mode) {
        self.mode = mode
        let sideways = mode == .horizontal
        let sizes = pageSizes.map { size in
            let width = size.width.isFinite ? max(size.width, 0) : 0
            let height = size.height.isFinite ? max(size.height, 0) : 0
            return sideways ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
        }
        let columnWidth = sizes.map(\.width).max() ?? 0
        let before = sizes.first?.height ?? 0, after = sizes.last?.height ?? 0

        var frames = [CGRect](repeating: .zero, count: sizes.count)
        var rows: [Row] = []
        var y = before + Self.topMargin
        for (index, page) in sizes.enumerated() {
            let x = (columnWidth - page.width) / 2
            frames[index] = sideways ? CGRect(x: y, y: x, width: page.height, height: page.width)
                                     : CGRect(x: x, y: y, width: page.width, height: page.height)
            rows.append(Row(y: y, height: page.height, pages: index..<(index + 1)))
            y += page.height + Self.gap
        }

        self.frames = frames
        self.rows = rows
        span = before...(rows.last.map { $0.y + $0.height + Self.bottomMargin } ?? before)
        let length = span.upperBound + after
        size = rows.isEmpty ? .zero : sideways ? CGSize(width: length, height: columnWidth)
                                               : CGSize(width: columnWidth, height: length)
    }

    func column(_ point: CGPoint) -> CGPoint {
        mode == .horizontal ? CGPoint(x: point.y, y: point.x) : point
    }

    func column(_ rect: CGRect) -> CGRect {
        mode == .horizontal && !rect.isNull ? CGRect(x: rect.minY, y: rect.minX, width: rect.height, height: rect.width)
                                            : rect
    }

    /// The zoom at which the document fills the viewport's width
    /// (continuous), or every page fits it whole (horizontal); nil when
    /// there is nothing to fit.
    func fitScale(viewport: CGSize) -> CGFloat? {
        guard viewport.width.isFinite, viewport.width > 0 else { return nil }
        guard mode == .horizontal else { return size.width > 0 ? viewport.width / size.width : nil }
        let widest = frames.map(\.width).max() ?? 0
        guard viewport.height.isFinite, viewport.height > 0, widest > 0, size.height > 0 else { return nil }
        return min(viewport.width / widest, viewport.height / size.height)
    }

    /// The page under a document point. With `nearest`, a point in a gap or
    /// beside the pages gives the closest page (ties go to the earlier one).
    func pageIndex(at point: CGPoint, nearest: Bool) -> Int? {
        guard !rows.isEmpty, point.x.isFinite, point.y.isFinite else { return nil }
        let y = column(point).y
        // First row whose bottom is at or below the point.
        let candidate = firstRow { $0.y + $0.height >= y }
        if !nearest {
            guard candidate < rows.count, rows[candidate].y <= y else { return nil }
            return rows[candidate].pages.first { frames[$0].contains(point) }
        }
        var row = min(candidate, rows.count - 1)
        if row > 0, rows[row].y > y,
           y - (rows[row - 1].y + rows[row - 1].height) <= rows[row].y - y {
            row -= 1
        }
        var best: (page: Int, distance: CGFloat)?
        for page in rows[row].pages {
            let distance = Self.distance(from: point, to: frames[page])
            if best == nil || distance < best!.distance { best = (page, distance) }
        }
        return best?.page
    }

    /// Rows that overlap `rect` along the pages' axis.
    func rows(intersecting rect: CGRect) -> Range<Int> {
        let span = column(rect)
        guard !span.isNull, span.minY.isFinite, span.maxY.isFinite else { return 0..<0 }
        let lower = firstRow { $0.y + $0.height > span.minY }
        let upper = firstRow { $0.y >= span.maxY }
        return lower..<max(lower, upper)
    }

    /// The page the reader is on: the one with the largest area inside
    /// `visible` (ties go to the earlier page), or the last one when the
    /// content is scrolled to the very end.
    func currentPage(visible: CGRect, scrolledToEnd: Bool) -> Int {
        guard let lastRow = rows.last else { return 0 }
        if scrolledToEnd {
            return lastRow.pages.upperBound - 1
        }
        guard visible.width.isFinite, visible.height.isFinite, !visible.isNull else { return 0 }
        var best: (page: Int, amount: CGFloat)?
        for row in rows(intersecting: visible) {
            for page in rows[row].pages {
                let area = Self.area(frames[page].intersection(visible))
                if area > 0, best == nil || area > best!.amount { best = (page, area) }
            }
        }
        if let best { return best.page }
        return pageIndex(at: CGPoint(x: visible.midX, y: visible.midY), nearest: true) ?? 0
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
