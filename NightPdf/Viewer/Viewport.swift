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
/// are document points times `zoom`.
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

    /// Jumps put their target this far below the unobscured top, so a
    /// heading doesn't sit flush under the bar; the saved position is read
    /// at the same line.
    static let readingMargin: CGFloat = 12
    /// How much of the unobscured height one step scrolls, leaving a few
    /// lines of overlap to read on from.
    static let stepFraction: CGFloat = 0.8
    /// Room kept around a match scrolled into view without a band (Mac).
    static let revealMargin: CGFloat = 8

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

    /// The document y of the reading line.
    var readingLine: CGFloat {
        origin.y + (insets.top + Self.readingMargin) / zoom
    }

    /// The scroll range of `origin.y`: the document's top can come down to
    /// the bottom of the top bar, its end up to the top of the bottom bar.
    private var yRange: ClosedRange<CGFloat> {
        let low = -insets.top / zoom
        let high = layout.size.height - size.height / zoom + insets.bottom / zoom
        return low...max(low, high)
    }

    /// `origin` moved into the scroll range. A document narrower than the
    /// unobscured width is centred in it.
    func clamped(_ origin: CGPoint) -> CGPoint {
        let available = size.width - insets.left - insets.right
        let contentWidth = layout.size.width * zoom
        let x: CGFloat
        if contentWidth <= available {
            x = -(insets.left + (available - contentWidth) / 2) / zoom
        } else {
            let low = -insets.left / zoom
            let high = layout.size.width - size.width / zoom + insets.right / zoom
            x = min(max(origin.x, low), max(low, high))
        }
        return CGPoint(x: x, y: min(max(origin.y, yRange.lowerBound), yRange.upperBound))
    }

    /// Whether the content is scrolled to its very end (and can scroll at
    /// all: a document that fits is at its start, not its end).
    var isScrolledToEnd: Bool {
        yRange.upperBound > yRange.lowerBound && origin.y >= yRange.upperBound - 0.5 / zoom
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

    /// Where to scroll to show a destination: its point on the reading line.
    /// A destination without a point goes to the top of its page as shown.
    /// One without one coordinate keeps that axis at the page's top-left as
    /// shown (a /FitH top on a page rotated 90° still lands on the page
    /// top). x stays where it is unless the page is off to the side (and the
    /// point with it).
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
        let frame = layout.frames[page]
        let target = CGPoint(x: frame.minX + display.x, y: frame.minY + display.y)
        guard target.x.isFinite, target.y.isFinite else { return nil }

        var origin = self.origin
        origin.y = target.y - (insets.top + Self.readingMargin) / zoom
        // A reading destination's point can sit beside its page (in a margin
        // of the view); it is in view, so x stays for it too.
        let band = unobscured
        let pageInView = frame.maxX > band.minX && frame.minX < band.maxX
        if !pageInView && !(band.minX...band.maxX).contains(target.x) {
            origin.x = frame.minX - insets.left / zoom
        }
        return clamped(origin)
    }

    /// The spot on the reading line, as a page destination: what `origin(for:)`
    /// takes back to this origin. nil when there is nothing on screen.
    func readingDestination() -> PageDestination? {
        guard isUsable else { return nil }
        let point = CGPoint(x: unobscured.minX + 1 / zoom, y: readingLine)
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
    /// With a band (iOS: the screen-point y range clear of the bars and the
    /// keyboard), a match outside it is moved so its centre sits 40 % of the
    /// way down the band, and centred horizontally if it isn't fully in view.
    /// Without one (Mac), the view scrolls as little as it can to show the
    /// rectangle and `revealMargin` around it.
    func origin(revealing rect: CGRect, band: ClosedRange<CGFloat>?) -> CGPoint? {
        guard isUsable, !rect.isNull,
              [rect.minX, rect.minY, rect.width, rect.height].allSatisfy(\.isFinite) else { return nil }
        let result: CGPoint
        if let band {
            let view = CGRect(x: (rect.minX - origin.x) * zoom, y: (rect.minY - origin.y) * zoom,
                              width: rect.width * zoom, height: rect.height * zoom)
            let fitsHorizontally = view.minX >= insets.left && view.maxX <= size.width - insets.right
            if band.contains(view.minY) && band.contains(view.maxY) && fitsHorizontally { return nil }
            var moved = origin
            let anchor = band.lowerBound + (band.upperBound - band.lowerBound) * 0.4
            moved.y += (view.midY - anchor) / zoom
            if !fitsHorizontally {
                let centre = insets.left + (size.width - insets.left - insets.right) / 2
                moved.x += (view.midX - centre) / zoom
            }
            result = clamped(moved)
        } else {
            let target = rect.insetBy(dx: -Self.revealMargin / zoom, dy: -Self.revealMargin / zoom)
            let shown = unobscured
            if shown.contains(target) { return nil }
            func shift(_ low: CGFloat, _ high: CGFloat, _ shownLow: CGFloat, _ shownHigh: CGFloat) -> CGFloat {
                if high - low > shownHigh - shownLow || low < shownLow { return low - shownLow }
                if high > shownHigh { return high - shownHigh }
                return 0
            }
            result = clamped(CGPoint(x: origin.x + shift(target.minX, target.maxX, shown.minX, shown.maxX),
                                     y: origin.y + shift(target.minY, target.maxY, shown.minY, shown.maxY)))
        }
        return result == clamped(origin) ? nil : result
    }

    /// About a screenful forward or back.
    func origin(stepping forward: Bool) -> CGPoint {
        let step = Self.stepFraction * unobscured.height
        return clamped(CGPoint(x: origin.x, y: origin.y + (forward ? step : -step)))
    }

    // MARK: - Zoom

    /// The zoom that fills the width between the side insets (continuous and
    /// two-up), or fits the whole page between all insets (single).
    func fitZoom(horizontalSafeInsets: CGFloat) -> CGFloat? {
        let width = size.width - horizontalSafeInsets
        switch layout.mode {
        case .continuous, .twoUp:
            return layout.fitScale(viewportWidth: width)
        case .single:
            let height = size.height - insets.top - insets.bottom
            return layout.fitWholeScale(page: 0, viewport: CGSize(width: width, height: height))
        }
    }

    /// `fitZoom` with this viewport's side insets.
    var fit: CGFloat? {
        fitZoom(horizontalSafeInsets: insets.left + insets.right)
    }
}
