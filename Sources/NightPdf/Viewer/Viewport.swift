//
//  Viewport.swift
//  NightPdf
//

import CoreGraphics

/// What the document view shows, as plain numbers: the laid-out document, the
/// zoom, which document point is at the view's top-left, and how much of the
/// view the bars cover. Every scroll position the reader computes (jumps,
/// the saved reading spot, the current page, revealing a match, stepping)
/// comes from here, so iOS and the Mac share one tested implementation and
/// only translate `origin` to and from their scroll views.
///
/// Document points are the layout's (`DocumentLayout`, y down); screen points
/// are document points times `zoom`. The scroll rules are written in the
/// layout's column coordinates (`DocumentLayout.column`), where the pages
/// run along y in both layouts.
nonisolated struct Viewport: Sendable {
    var layout: DocumentLayout
    /// Geometry of the layout's pages, in layout order.
    var pages: [PageGeometry]
    /// Screen points per document point.
    var zoom: CGFloat
    /// The document point at the view's top-left corner.
    var origin: CGPoint
    /// The view's size in screen points.
    var size: CGSize
    /// Screen points covered by bars along each edge.
    var insets: (top: CGFloat, left: CGFloat, bottom: CGFloat, right: CGFloat)

    /// Jumps put their target this far past the unobscured start (below the
    /// top; right of the left edge in the horizontal layout), so a heading
    /// doesn't sit flush under the bar; the saved position is read at the
    /// same line.
    static let readingMargin: CGFloat = 12
    /// How much of the unobscured length along the pages one step scrolls,
    /// leaving a few lines of overlap to read on from.
    static let stepFraction: CGFloat = 0.8
    static let dragStrip: CGFloat = 48

    init(layout: DocumentLayout, pages: [PageGeometry], zoom: CGFloat, origin: CGPoint, size: CGSize,
         insets: (top: CGFloat, left: CGFloat, bottom: CGFloat, right: CGFloat) = (0, 0, 0, 0)) {
        self.layout = layout
        self.pages = pages
        self.zoom = zoom
        self.origin = origin
        self.size = size
        self.insets = insets
    }

    /// Whether the numbers describe something on screen: a positive finite
    /// zoom and size, a finite origin, and pages to show.
    var isUsable: Bool {
        zoom.isFinite && zoom > 0 && size.width.isFinite && size.height.isFinite && size.width > 0
            && size.height > 0 && origin.x.isFinite && origin.y.isFinite
            && [insets.top, insets.left, insets.bottom, insets.right].allSatisfy(\.isFinite)
            && !layout.frames.isEmpty && pages.count == layout.frames.count
    }

    /// The whole view, in document points.
    var visible: CGRect {
        CGRect(x: origin.x, y: origin.y, width: size.width / zoom, height: size.height / zoom)
    }

    /// The part of the view no bar covers, in document points.
    var unobscured: CGRect {
        CGRect(x: origin.x + insets.left / zoom, y: origin.y + insets.top / zoom,
               width: max(size.width - insets.left - insets.right, 0) / zoom,
               height: max(size.height - insets.top - insets.bottom, 0) / zoom)
    }

    var column: (origin: CGPoint, size: CGSize, document: CGSize,
                 insets: (top: CGFloat, left: CGFloat, bottom: CGFloat, right: CGFloat)) {
        guard layout.mode == .horizontal else { return (origin, size, layout.size, insets) }
        return (layout.column(origin), CGSize(width: size.height, height: size.width),
                CGSize(width: layout.size.height, height: layout.size.width),
                (insets.left, insets.top, insets.right, insets.bottom))
    }

    /// The column y of the reading line.
    var readingLine: CGFloat {
        column.origin.y + (column.insets.top + Self.readingMargin) / zoom
    }

    /// The scroll range of the column `origin.y`: the document's start can
    /// come to the end of the bar before it, its end to the start of the bar
    /// after it. `ends` are the same for the pages and their margins
    /// (`DocumentLayout.span`), leaving the padding out: where the document
    /// opens, and where `start` and `end` (Home and End) go.
    private var yRange: ClosedRange<CGFloat> {
        let column = self.column
        let low = -column.insets.top / zoom
        let high = column.document.height - column.size.height / zoom + column.insets.bottom / zoom
        return low...max(low, high)
    }

    private var ends: ClosedRange<CGFloat> {
        let column = self.column
        let low = layout.span.lowerBound - column.insets.top / zoom
        let high = layout.span.upperBound - column.size.height / zoom + column.insets.bottom / zoom
        return low...max(low, high)
    }

    var start: CGPoint {
        clamped(layout.column(CGPoint(x: column.origin.x, y: ends.lowerBound)))
    }

    var end: CGPoint {
        clamped(layout.column(CGPoint(x: column.origin.x, y: ends.upperBound)))
    }

    /// `origin` moved into the scroll range. Across the pages, the document
    /// may go until only a strip of it (`dragStrip`) is left in the
    /// unobscured area, or with `centred` (where a layout starts), if no
    /// wider than that area, in the middle.
    func clamped(_ origin: CGPoint, centred: Bool = false) -> CGPoint {
        let column = self.column, point = layout.column(origin)
        let area = column.size.width - column.insets.left - column.insets.right
        let strip = min(Self.dragStrip, column.document.width * zoom, area)
        let low = -(column.size.width - column.insets.right - strip) / zoom
        let high = column.document.width - (column.insets.left + strip) / zoom
        let x = centred && column.document.width * zoom <= area + 0.5
            ? (column.document.width - (column.size.width - column.insets.right + column.insets.left) / zoom) / 2
            : min(max(point.x, low), high)
        return layout.column(CGPoint(x: x, y: min(max(point.y, yRange.lowerBound), yRange.upperBound)))
    }

    /// Whether the content is scrolled to its end, or on into the padding
    /// after it (and can scroll at all: a document that fits is at its
    /// start, not its end).
    var isScrolledToEnd: Bool {
        ends.upperBound > ends.lowerBound && column.origin.y >= ends.upperBound - 0.5 / zoom
    }

    // MARK: - Pages

    /// A point in a page's user space, in document points.
    func documentPoint(_ user: CGPoint, page: Int) -> CGPoint {
        let frame = layout.frames[page]
        let display = user.applying(pages[page].toDisplay)
        return CGPoint(x: frame.minX + display.x, y: frame.minY + display.y)
    }

    /// The page nearest a document point, and the point in its user space.
    func userPoint(_ document: CGPoint) -> (page: Int, point: CGPoint)? {
        guard let page = layout.pageIndex(at: document, nearest: true), pages.indices.contains(page) else {
            return nil
        }
        let frame = layout.frames[page]
        let display = CGPoint(x: document.x - frame.minX, y: document.y - frame.minY)
        return (page, display.applying(pages[page].fromDisplay))
    }

    /// A page rectangle in user space, as a document rectangle.
    func documentRect(_ user: CGRect, page: Int) -> CGRect {
        let frame = layout.frames[page]
        return user.applying(pages[page].toDisplay).offsetBy(dx: frame.minX, dy: frame.minY)
    }

    // MARK: - Jumps

    /// Where to scroll to show a destination: its point on the reading line,
    /// as far as the scroll range allows (past `end`, into the padding), but
    /// never before the document's start (`start`). A destination without a
    /// point goes to the start of its page as shown.
    /// One without one coordinate keeps that axis at the page's top-left as
    /// shown (a /FitH top on a page rotated 90° still lands on the page
    /// top). Across the pages the position stays unless the page is off to
    /// the side (and the point with it).
    /// nil when there is nothing to scroll.
    func origin(for destination: PageDestination) -> CGPoint? {
        guard isUsable, pages.indices.contains(destination.pageIndex) else { return nil }
        let page = destination.pageIndex
        let geometry = pages[page]
        let display: CGPoint
        if destination.left == nil && destination.top == nil {
            display = .zero
        } else {
            // For a missing coordinate, the user-space value of the page's
            // top-left corner as shown, whichever way the page is rotated.
            let corner = CGPoint.zero.applying(geometry.fromDisplay)
            let user = CGPoint(x: destination.left ?? corner.x, y: destination.top ?? corner.y)
            display = user.applying(geometry.toDisplay)
        }
        let shown = layout.frames[page]
        let target = layout.column(CGPoint(x: shown.minX + display.x, y: shown.minY + display.y))
        guard target.x.isFinite, target.y.isFinite else { return nil }

        let column = self.column, frame = layout.column(shown)
        var origin = column.origin
        origin.y = max(target.y - (column.insets.top + Self.readingMargin) / zoom, ends.lowerBound)
        // A reading destination's point can sit beside its page (in a margin
        // of the view); it is in view, so x stays for it too.
        let band = layout.column(unobscured)
        let pageInView = frame.maxX > band.minX && frame.minX < band.maxX
        if !pageInView && !(band.minX...band.maxX).contains(target.x) {
            origin.x = frame.minX - column.insets.left / zoom
        }
        return clamped(layout.column(origin))
    }

    /// The spot on the reading line, as a page destination: what `origin(for:)`
    /// takes back to this origin. nil when there is nothing on screen.
    func readingDestination() -> PageDestination? {
        guard isUsable else { return nil }
        let point = layout.column(CGPoint(x: layout.column(unobscured).minX + 1 / zoom, y: readingLine))
        guard let (page, user) = userPoint(point), user.x.isFinite, user.y.isFinite else { return nil }
        return PageDestination(pageIndex: page, left: user.x, top: user.y)
    }

    /// The page the reader is on (largest unobscured area; see
    /// `DocumentLayout.currentPage`).
    func currentPage(scrolledToEnd: Bool) -> Int {
        layout.currentPage(visible: unobscured, scrolledToEnd: scrolledToEnd)
    }

    /// Where to scroll to bring a document rectangle into view; nil when it
    /// already is (or can't be placed).
    ///
    /// `band` is the screen-point y range a match reads comfortably in (clear
    /// of the bars, and on iOS the keyboard): a match outside it is moved so
    /// its centre sits 40 % of the way down the band, and centred
    /// horizontally if it isn't fully in view. In the horizontal layout the
    /// two trade places: 40 % of the way across the unobscured width, and
    /// centred in the band.
    func origin(revealing rect: CGRect, band: ClosedRange<CGFloat>) -> CGPoint? {
        guard isUsable, !rect.isNull,
              [rect.minX, rect.minY, rect.width, rect.height].allSatisfy(\.isFinite) else { return nil }
        let view = layout.column(CGRect(x: (rect.minX - origin.x) * zoom, y: (rect.minY - origin.y) * zoom,
                                        width: rect.width * zoom, height: rect.height * zoom))
        let sides = insets.left...max(insets.left, size.width - insets.right)
        let (along, across) = layout.mode == .horizontal ? (sides, band) : (band, sides)
        let fitsAcross = across.contains(view.minX) && across.contains(view.maxX)
        if along.contains(view.minY) && along.contains(view.maxY) && fitsAcross { return nil }
        var moved = column.origin
        let anchor = along.lowerBound + (along.upperBound - along.lowerBound) * 0.4
        moved.y += (view.midY - anchor) / zoom
        if !fitsAcross {
            moved.x += (view.midX - (across.lowerBound + across.upperBound) / 2) / zoom
        }
        let result = clamped(layout.column(moved))
        return result == clamped(origin) ? nil : result
    }

    /// About a screenful forward or back.
    func origin(stepping forward: Bool) -> CGPoint {
        let step = Self.stepFraction * layout.column(unobscured).height
        var origin = column.origin
        origin.y += forward ? step : -step
        return clamped(layout.column(origin))
    }

    // MARK: - Zoom

    /// The zoom that fills the width between the side insets (continuous),
    /// or fits every page whole between them and the top and bottom insets
    /// (horizontal).
    func fitZoom(horizontalSafeInsets: CGFloat) -> CGFloat? {
        layout.fitScale(viewport: CGSize(width: size.width - horizontalSafeInsets,
                                         height: size.height - insets.top - insets.bottom))
    }

    /// `fitZoom` with this viewport's side insets.
    var fit: CGFloat? {
        fitZoom(horizontalSafeInsets: insets.left + insets.right)
    }
}
