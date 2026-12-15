//
//  DocumentLayout.swift
//  NightPdf
//

import CoreGraphics

/// Where every page sits in the document, in display points at scale 1.
/// The views scale the whole document by their zoom.
///
/// Continuous: one column as wide as the widest page, pages centred, 6 pt
/// above the first page, 12 pt between pages, 6 pt below the last. Single:
/// one page, for paged layouts.
nonisolated struct DocumentLayout: Sendable {
    enum Mode: Sendable { case continuous, single }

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
        case .single:
            if !sizes.isEmpty { groups.append(sizes.indices) }
        }

        var frames = [CGRect](repeating: .zero, count: sizes.count)
        var rows: [Row] = []
        var y = Self.topMargin
        for pages in groups {
            let height = pages.map { sizes[$0].height }.max() ?? 0
            for index in pages {
                let page = sizes[index]
                let x = (columnWidth - page.width) / 2
                frames[index] = CGRect(x: x, y: y, width: page.width, height: page.height)
            }
            rows.append(Row(y: y, height: height, pages: pages))
            y += height + Self.gap
        }

        self.frames = frames
        self.rows = rows
        size = rows.last.map { CGSize(width: columnWidth, height: $0.y + $0.height + Self.bottomMargin) } ?? .zero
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
