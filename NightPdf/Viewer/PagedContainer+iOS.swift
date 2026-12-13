//
//  PagedContainer+iOS.swift
//  NightPdf
//

#if os(iOS)
import UIKit

/// The paged layout: a horizontally paging scroll view with three recycled
/// zooming cells, the current page and its neighbours. Each page is one view
/// width plus a gap apart, so a swipe shows the gap between pages and each
/// page keeps its own zoom while it is on screen.
final class PagedContainer: UIScrollView {
    /// Between pages while swiping, in screen points.
    static let gap: CGFloat = 12
    let cells = (0..<3).map { _ in PageCell() }

    init(delegate: UIScrollViewDelegate) {
        super.init(frame: .zero)
        isPagingEnabled = true
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        scrollsToTop = false
        alwaysBounceHorizontal = true
        backgroundColor = .clear
        self.delegate = delegate
        for cell in cells {
            cell.delegate = delegate
            cell.scrollsToTop = false
            cell.centresVertically = true
            addSubview(cell)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The page nearest the scroll position.
    var page: Int {
        bounds.width > 0 ? Int((contentOffset.x / bounds.width).rounded()) : 0
    }

    func cell(showing page: Int) -> PageCell? {
        cells.first { $0.page == page }
    }

    /// Forgets the layers the document view took back (a new document or
    /// layout recycles every live layer).
    func dropStaleCells(live: [Int: PageLayer]) {
        for cell in cells {
            guard let page = cell.page else { continue }
            if cell.pageLayer == nil || live[page] !== cell.pageLayer {
                cell.page = nil
                cell.pageLayer = nil
            }
        }
    }
}

/// One page of the paged layout, zoomable on its own.
final class PageCell: ZoomingScrollView {
    var page: Int?
    var pageLayer: PageLayer?
    /// Goes to the whole-page fit at the next placement.
    var needsFit = true
}

extension DocumentView {
    func layoutPaged(safe: UIEdgeInsets) {
        ios.scrollView.isHidden = true
        let pager: PagedContainer
        if let existing = ios.pager {
            pager = existing
        } else {
            pager = PagedContainer(delegate: self)
            insertSubview(pager, aboveSubview: ios.scrollView)
            ios.pager = pager
        }
        guard let document, document.pageCount > 0 else { return }
        let width = bounds.width + PagedContainer.gap
        let page = layoutPages.lowerBound
        withoutScrollCallbacks {
            let frame = CGRect(x: 0, y: 0, width: width, height: bounds.height)
            let contentSize = CGSize(width: width * CGFloat(document.pageCount), height: bounds.height)
            if pager.frame != frame || pager.contentSize != contentSize {
                pager.frame = frame
                pager.contentSize = contentSize
                pager.contentOffset = CGPoint(x: CGFloat(page) * width, y: 0)
                // The current page refits with the shared rules (or keeps a
                // chosen zoom); the others start over.
                for cell in pager.cells where cell.page != page { cell.needsFit = true }
            }
            tileCells(around: page)
        }
    }

    func removePager() {
        guard let pager = ios.pager else { return }
        pager.cells.forEach(release)
        pager.removeFromSuperview()
        ios.pager = nil
    }

    /// Cells for a page and its neighbours, placed and fitted.
    func tileCells(around page: Int) {
        guard let pager = ios.pager, let document, document.pageCount > 0 else { return }
        let wanted = max(page - 1, 0)...min(page + 1, document.pageCount - 1)
        for cell in pager.cells {
            if let shown = cell.page, !wanted.contains(shown) { release(cell) }
        }
        for wantedPage in wanted where pager.cell(showing: wantedPage) == nil {
            guard let cell = pager.cells.first(where: { $0.page == nil }) else { break }
            configure(cell, page: wantedPage)
        }
        for cell in pager.cells where cell.page != nil {
            place(cell, in: pager)
        }
    }

    private func configure(_ cell: PageCell, page: Int) {
        guard let document else { return }
        let single = DocumentLayout(pageSizes: [document.pages[page].size], mode: .single)
        cell.page = page
        cell.setDocumentSize(single.size)
        let layer = pageLayer(forPage: page)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.frame = single.frames[0]
        cell.contentView.layer.addSublayer(layer)
        CATransaction.commit()
        cell.pageLayer = layer
        cell.needsFit = true
    }

    private func place(_ cell: PageCell, in pager: PagedContainer) {
        guard let page = cell.page, let document else { return }
        let frame = CGRect(x: CGFloat(page) * pager.bounds.width, y: 0, width: bounds.width, height: bounds.height)
        if cell.frame != frame { cell.frame = frame }
        cell.obscured = ios.lastSafeInsets
        let single = DocumentLayout(pageSizes: [document.pages[page].size], mode: .single)
        let available = CGSize(width: bounds.width - cell.obscured.left - cell.obscured.right,
                               height: bounds.height - cell.obscured.top - cell.obscured.bottom)
        guard let fit = single.fitWholeScale(page: 0, viewport: available) else { return }
        cell.setZoomLimits(Self.zoomRange(fit: fit))
        if cell.needsFit {
            cell.needsFit = false
            cell.setZoom(fit)
            cell.contentOffset = cell.clampedOffset(CGPoint(x: -CGFloat.infinity, y: -CGFloat.infinity))
        }
        cell.updateInsets()
    }

    /// Gives a cell's page layer back to the document view.
    private func release(_ cell: PageCell) {
        if let layer = cell.pageLayer, let page = cell.page, livePageLayers[page] === layer {
            recycle(layer)
        }
        cell.page = nil
        cell.pageLayer = nil
    }

    func pagerDidScroll(_ pager: PagedContainer) {
        guard ios.callbackSuppression == 0, !ios.isLayingOut, let document, document.pageCount > 0 else { return }
        if pager.isTracking { userDidInteract() }
        let page = min(max(pager.page, 0), document.pageCount - 1)
        guard page != layoutPages.lowerBound else { return }
        withoutScrollCallbacks { tileCells(around: page) }
        pagedPageDidChange(to: page)
    }

    /// The swipe ended: pages off screen go back to their fit, ready for the
    /// next swipe.
    func pagerDidSettle() {
        guard let pager = ios.pager else { return }
        withoutScrollCallbacks {
            for cell in pager.cells where cell.page != nil && cell.page != layoutPages.lowerBound {
                cell.needsFit = true
                place(cell, in: pager)
            }
        }
    }

    /// The paged layout moved to another page.
    func pagedPageDidChange(to page: Int) {
        setPagedLayoutPage(page)
        // This page's own zoom decides whether the zoom follows the fit.
        didEndZooming()
    }
}
#endif
