//
//  DocumentView.swift
//  NightPdf
//

import QuartzCore
internal import NightPdfCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Shows a `HayroDocument` and reads it with the reader: vertical or
/// horizontal scrolling, zoom, jumps, links, search highlights, the saved
/// position.
///
/// This file holds everything that doesn't depend on UIKit or AppKit
/// scrolling, working through the core's `Viewport` and `PageLayer`. The platform files
/// (DocumentView+iOS.swift, DocumentView+macOS.swift) own the scroll views,
/// gestures, keys, selection and accessibility, keep their stored state in
/// `ios` / `mac`, and provide the `platform…` hooks this file calls. They in
/// turn call `didLayout()`, `didScroll()`, `didEndZooming()` and
/// `userDidInteract()` as those things happen.
final class DocumentView: PlatformView {
    // MARK: In

    /// Set once, before the first layout.
    var document: HayroDocument? {
        didSet {
            guard document !== oldValue else { return }
            currentPageIndex = 0
            pendingJump = nil
            anchor = nil
            hasLaidOut = false
            rebuildLayout()
            reusablePageLayers = []   // they hold the old document
        }
    }

    /// Switching keeps the current page, shows its start, fits the new
    /// layout, and adds nothing to the history.
    var layoutMode: PageLayout = .continuous {
        didSet {
            guard layoutMode != oldValue else { return }
            autoScales = true
            anchor = nil
            // Applied by the next layout, once the platform has the new layout's geometry.
            var pending = pendingJump ?? PendingJump()
            pending.destination = Destination(page: currentPageIndex)
            pendingJump = pending
            rebuildLayout()
            scheduleTextPrefetch(after: 0)
        }
    }

    /// Night pages. Live pages get new tiles in the new colors.
    var invertsPages = false {
        didSet {
            guard invertsPages != oldValue else { return }
            livePageLayers.values.forEach { $0.setNight(invertsPages) }
            #if os(macOS)
            platformPageColorsChanged()
            #endif
        }
    }

    var highlights = SearchHighlights() {
        didSet {
            guard highlights != oldValue else { return }
            refreshHighlights()
            // Ending a search trims the text cache; load the visible text again.
            scheduleTextPrefetch(after: 0)
        }
    }

    // MARK: Out

    private(set) var currentPageIndex = 0

    /// The spot on the reading line, in the page's user space: where `go(to:)`
    /// comes back to the same scroll position. Doesn't need a window, so it
    /// can still be read after the view has left one (saving when a window
    /// closes).
    var readingDestination: Destination? {
        guard document != nil, let destination = platformViewport()?.readingDestination() else { return nil }
        // Until the reader scrolls, the spot jumped to, when the reading line
        // is on another page: the one before it near the end.
        if let anchor, anchor.page != destination.page { return anchor }
        return destination
    }

    /// Whether the zoom follows the fit as the view's size changes. Turned
    /// off by a zoom that ends more than 1 % away from the fit, on by one
    /// that ends within it (or Zoom to Fit).
    private(set) var autoScales = true

    var zoom: CGFloat {
        platformViewport()?.zoom ?? 1
    }

    /// The selected text; nil when nothing (or only whitespace) is selected.
    var selectedText: String? {
        guard let text = platformSelectedText, !text.isEmpty else { return nil }
        return text
    }

    /// The current page changed (not called for the first page).
    var onPageChange: ((Int) -> Void)?
    /// What is shown may have moved: after any scroll, zoom or layout.
    var onMove: (() -> Void)?
    /// A jump that belongs in the history is about to happen, from the
    /// reading position to `to`.
    var onJump: ((_ from: Destination, _ to: Destination) -> Void)?
    /// The window's scene became active (true) or stopped being active.
    var onSceneActivity: ((Bool) -> Void)?

    #if os(iOS)
    /// Height of the floating bars over the bottom of the view, beyond the
    /// safe area. The layouts leave room for it so the end of the document
    /// can scroll clear of the bars.
    var bottomObscuredHeight: CGFloat = 0 {
        didSet {
            if bottomObscuredHeight != oldValue { setNeedsLayout() }
        }
    }
    /// A finger went down anywhere in the window (true), or the last one lifted.
    var onTouch: ((Bool) -> Void)?
    /// A single tap that wasn't on a link and didn't clear a selection.
    var onBackgroundTap: (() -> Void)?
    /// All iOS stored state; the class is in DocumentView+iOS.swift.
    let ios = IOSState()
    #else
    /// The view's window is closing; the view lets go of the document
    /// right after.
    var onClose: (() -> Void)?
    /// All Mac stored state; the class is in DocumentView+macOS.swift.
    let mac = MacState()
    #endif

    // MARK: Layout state (read by the platform files)

    /// Where the pages sit, in document points: the core's layout, and what it says.
    private(set) var layout: Layout?
    private(set) var frames: [CGRect] = []
    private(set) var layoutSize = CGSize.zero
    /// Pages with a layer on screen (or just off it), by page index.
    private(set) var livePageLayers: [Int: PageLayer] = [:]

    // MARK: Private state

    private struct PendingJump {
        var destination: Destination?
        var zoom: CGFloat?
        var completions: [() -> Void] = []
    }

    /// A jump or restore asked for before the view could scroll.
    private var pendingJump: PendingJump?
    /// The last restore or plain jump, applied again on every layout until
    /// the reader scrolls or zooms: the first layout can come before the bars'
    /// final insets are known, which would leave a reopened file a bar's
    /// height off.
    private var anchor: Destination?
    private var hasLaidOut = false
    private var startsCentred = false
    private var acrossShift: CGFloat = 0
    private var acrossGeometry: (size: CGSize, insets: Insets)?
    private var reusablePageLayers: [PageLayer] = []
    /// The content area (view size minus insets) the render base was made
    /// for, and the backing scale; nil until the first layout.
    private var renderArea: CGSize?
    private var renderBacking: CGFloat = 2
    /// The zoom the tiles are rendered for, once the reader has zoomed away
    /// from the fit (`limitTiles`); nil: the fit.
    private var renderZoom: CGFloat?
    /// iOS: the area waiting for its 0.3 s to pass.
    private var renderAreaTask: (area: CGSize, task: Task<Void, Never>)?
    private var prefetchTask: Task<Void, Never>?
    private var tileRefreshTask: Task<Void, Never>?
    private var tileCheckTask: Task<Void, Never>?
    /// Whether a check of the tiles or a refresh of them is still to come.
    var isTendingTiles: Bool { tileRefreshTask != nil || tileCheckTask != nil }
    private var revealTask: Task<Void, Never>?

    /// At rest, tiles further than this from the screen's pixel density
    /// (either way, as a fraction of it) are rendered again at the screen's
    /// (`limitTiles`): one tile pixel to one screen pixel, anything else is
    /// resampled, and blurs.
    static let tileDensityTolerance: CGFloat = 1e-6
    /// While a pinch is in progress, tiles are rendered again only beyond
    /// this factor either way, not for every frame of it.
    static let pinchDensitySlack: CGFloat = 1.25
    static let zoomStep: CGFloat = 1.25

    #if os(macOS)
    /// The canvas around and between the pages follows the page colors, not
    /// the system appearance: black around night pages, the light under-page
    /// gray around light ones.
    static func canvasColor(night: Bool) -> NSColor {
        guard !night else { return .black }
        var color = NSColor.underPageBackgroundColor
        NSAppearance(named: .aqua)?.performAsCurrentDrawingAppearance {
            color = NSColor.underPageBackgroundColor.usingColorSpace(.sRGB) ?? color
        }
        return color
    }
    #else
    /// The canvas around the pages follows the system appearance, not the
    /// page colors.
    static let canvasColor = UIColor { traits in
        traits.userInterfaceStyle == .dark ? .black : .secondarySystemBackground
    }
    #endif

    override init(frame: CGRect) {
        super.init(frame: frame)
        platformInstall()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: - Commands

    /// Moves to a destination's spot on the reading line. With
    /// `addsToHistory`, `onJump` hears about it first.
    func go(to destination: Destination, addsToHistory: Bool, animated: Bool = false) {
        guard let document, document.pageCount > 0 else { return }
        var destination = destination
        destination.page = min(max(destination.page, 0), document.pageCount - 1)
        if addsToHistory, var from = readingDestination {
            from.across = acrossShift
            onJump?(from, destination)
        }
        revealTask?.cancel()
        anchor = animated ? nil : destination
        if !move(to: destination, animated: animated) {
            var pending = pendingJump ?? PendingJump()
            pending.destination = destination
            pendingJump = pending
        }
    }

    /// The start of a page.
    func go(toPage page: Int, addsToHistory: Bool) {
        go(to: Destination(page: page), addsToHistory: addsToHistory)
    }

    /// Reopens at a saved spot and zoom (nil: fit). Waits for the first layout
    /// with a size; `completion` runs once the spot is really shown.
    func restore(to destination: Destination?, zoom: CGFloat?, completion: @escaping () -> Void) {
        var pending = pendingJump ?? PendingJump()
        pending.destination = destination
        pending.zoom = zoom
        pending.completions.append(completion)
        pendingJump = pending
        if hasLaidOut, platformViewport() != nil {
            applyPendingJump()
        }
    }

    /// Scrolls a search match into view, loading its page's text if needed.
    /// A newer reveal (or jump) replaces one still waiting for its text.
    func reveal(page: Int, range: NSRange) {
        guard let document, document.pages.indices.contains(page) else { return }
        revealTask?.cancel()
        revealTask = Task { [weak self] in
            guard let text = try? await document.text(onPage: page),
                  !Task.isCancelled, let self, self.document === document
            else { return }
            self.refreshHighlights(onPage: page)
            self.reveal(page: page, quads: text.quads(range: range))
        }
    }

    func zoomIn() {
        guard let viewport = platformViewport() else { return }
        setUserZoom(viewport.zoom * Self.zoomStep)
    }

    func zoomOut() {
        guard let viewport = platformViewport() else { return }
        setUserZoom(viewport.zoom / Self.zoomStep)
    }

    /// One page point per screen point (within the zoom range).
    func zoomToActualSize() {
        setUserZoom(1)
    }

    func zoomToFit() {
        guard let fit = platformViewport()?.fit() else { return }
        setUserZoom(fit)
    }

    func clearSelection() {
        platformClearSelection()
    }

    #if os(iOS)
    /// About a screenful forward or back (knocks). Never adds to the history.
    func step(forward: Bool) {
        guard let document, document.pageCount > 0 else { return }
        anchor = nil
        guard let viewport = platformViewport() else { return }
        platformScroll(to: viewport.originStepping(forward: forward, overlap: nil), animated: true)
    }
    #endif

    // MARK: - Links

    /// The link under a point in this view's coordinates, if any.
    func link(at viewPoint: CGPoint) -> Link? {
        pagePoint(at: viewPoint).flatMap { document?.core.linkAt(spot: $0) }
    }

    /// Internal links jump (with history); web, mail and phone links open
    /// in their apps; anything else does nothing.
    func follow(_ link: Link) {
        switch document?.core.resolved(action: link.action, current: currentPageIndex) {
        case .goTo(let destination):
            go(to: destination, addsToHistory: true)
        case .uri(let uri):
            guard let url = URL(string: uri) else { return }
            #if os(macOS)
            NSWorkspace.shared.open(url)
            #else
            UIApplication.shared.open(url)
            #endif
        default:
            break
        }
    }

    /// A point in this view's coordinates on the page nearest to it, in that
    /// page's user space. Assumes the viewport fills the view from its
    /// top-left corner, as both platforms lay it out.
    func pagePoint(at viewPoint: CGPoint) -> PagePoint? {
        guard let viewport = platformViewport() else { return nil }
        return viewport.pagePoint(document: viewport.documentPoint(view: viewPoint))
    }

    // MARK: - Zoom rules

    /// Double-tap and smart magnify: from the fit to twice the fit around the
    /// point, from anything else back to the fit.
    func toggleZoom(at viewPoint: CGPoint) {
        guard let viewport = platformViewport(), let fit = viewport.fit() else { return }
        setUserZoom(viewport.settledZoom(zoom: viewport.zoom) == fit ? 2 * fit : fit, centeredAt: viewPoint)
    }

    private func setUserZoom(_ zoom: CGFloat, centeredAt viewPoint: CGPoint? = nil) {
        guard let viewport = platformViewport(), let zoom = viewport.settledZoom(zoom: zoom) else { return }
        anchor = nil
        autoScales = zoom == viewport.fit()
        platformSetZoom(zoom, centeredAt: viewPoint, animated: true)
    }

    // MARK: - Called by the platform files

    /// After every layout pass, once the scroll geometry (content size,
    /// insets) is set. Applies a pending jump or restore, refits while
    /// `autoScales`, keeps the anchor, and updates the pages on screen.
    func didLayout() {
        guard document != nil, let viewport = platformViewport() else { return }
        let isFirst = !hasLaidOut
        hasLaidOut = true
        updateRenderArea(for: viewport, immediately: isFirst)

        // Refit, keeping the spot on the reading line (or the anchor).
        var target = anchor
        if autoScales, let fit = viewport.fit(), abs(viewport.zoom - fit) > fit * 0.0001 {
            if target == nil, !isFirst { target = readingDestination }
            platformSetZoom(fit, centeredAt: nil, animated: false)
            if !startsCentred, let fitted = platformViewport() {
                platformScroll(to: fitted.originAcross(across: acrossShift), animated: false)
            }
        }

        if pendingJump != nil {
            applyPendingJump()
        } else if isFirst {
            go(to: Destination(page: currentPageIndex), addsToHistory: false)
        } else if let target {
            if !move(to: target, animated: false) { return }
        }
        acrossGeometry = (viewport.size, viewport.insets)
        refreshPages()
        if isFirst { scheduleTextPrefetch(after: 0) }
    }

    /// After every scroll or zoom step.
    func didScroll() {
        refreshPages()
        scheduleTextPrefetch(after: 0.15)
    }

    /// When a user zoom (pinch, magnify) begins: the zoom is the reader's
    /// until it ends (`didEndZooming`), and layout passes on the way keep it
    /// rather than fit the pages again.
    func userWillZoom() {
        userDidInteract()
        autoScales = false
    }

    /// When a user zoom (pinch, magnify) ends: within 1 % of the fit snaps to
    /// it and follows it again; anything else is kept as the reader's zoom.
    func didEndZooming() {
        guard let viewport = platformViewport(), let zoom = viewport.settledZoom(zoom: viewport.zoom) else { return }
        autoScales = zoom == viewport.fit()
        if autoScales, abs(viewport.zoom - zoom) > zoom * 0.0001 {
            platformSetZoom(zoom, centeredAt: nil, animated: false)
        }
        didScroll()
    }

    /// The reader touched, scrolled or zoomed: the position is theirs now.
    func userDidInteract() {
        anchor = nil
    }

    /// What the platform's scroll geometry shows of the layout; nil when that is nothing.
    func makeViewport(zoom: CGFloat, origin: CGPoint, size: CGSize, insets: Insets) -> Viewport? {
        guard let layout else { return nil }
        let viewport = Viewport(layout: layout, zoom: zoom, origin: origin, size: size, insets: insets)
        return viewport.isUsable() ? viewport : nil
    }

    // MARK: - Page layers

    /// Gives every page the visible document rectangle touches a live layer in
    /// `platformContainerLayer`, plus a few more before and after
    /// (`Viewport.placed_pages`). Layers that fall out are recycled.
    func arrangePages(visible: CGRect) {
        guard let container = platformContainerLayer, let viewport = platformViewport(), !visible.isEmpty else { return }
        let placed = viewport.placedPages(visible: visible, backing: platformBackingScale)
        let pages = Set(placed.map(\.page))
        let changed = pages != Set(livePageLayers.keys)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (page, layer) in livePageLayers where !pages.contains(page) {
            recycle(layer)
        }
        for place in placed {
            let layer = pageLayer(forPage: place.page)
            layer.frame = place.frame
            layer.alignTiles(place.tileOffset)
            if layer.superlayer !== container { container.addSublayer(layer) }
        }
        CATransaction.commit()
        if changed { platformAccessibilityChanged() }
    }

    /// A live layer for a page: the one already showing it, or a recycled or
    /// new one with fresh tiles, the current colors, render base and
    /// highlights. The caller adds it to a layer tree and frames it.
    func pageLayer(forPage page: Int) -> PageLayer {
        if let layer = livePageLayers[page] { return layer }
        let document = document!
        let scale = renderScale
        let layer: PageLayer
        if let reused = reusablePageLayers.popLast() {
            reused.show(document: document, pageIndex: page, night: invertsPages, renderScale: scale)
            layer = reused
        } else {
            layer = PageLayer(document: document, pageIndex: page, night: invertsPages, renderScale: scale)
        }
        livePageLayers[page] = layer
        refreshHighlights(onPage: page)
        return layer
    }

    /// Takes a page layer off the screen and keeps a few, without their
    /// tiles, for reuse.
    func recycle(_ layer: PageLayer) {
        if livePageLayers[layer.pageIndex] === layer {
            livePageLayers[layer.pageIndex] = nil
        }
        layer.removeFromSuperlayer()
        layer.clear()
        if reusablePageLayers.count < 4 { reusablePageLayers.append(layer) }
    }

    /// Memory is short: no spare page layers, no tiles off screen, and the
    /// document lets go of its caches (decoded pages, glyphs, text).
    func releaseMemory() {
        reusablePageLayers.removeAll()
        let visible = platformViewport()?.visible() ?? .null
        for layer in livePageLayers.values where !isOnScreen(layer, visible: visible) {
            layer.dropTiles()
        }
        document?.core.trim()
        // The pages on screen need their text back (cursor, Look Up, selection, accessibility).
        scheduleTextPrefetch(after: 0)
    }

    /// Whether a live layer shows part of the visible document rectangle (of
    /// `layout`).
    func isOnScreen(_ layer: PageLayer, visible: CGRect) -> Bool {
        layer.frame.intersects(visible)
    }

    // MARK: - Render base

    /// The tiles' `contentsScale`: backing scale × the zoom the tiles are
    /// for. That zoom is the fit the render area gives until the
    /// reader zooms, then `renderZoom`.
    var renderScale: CGFloat {
        if let renderZoom {
            return min(PageLayer.renderScale(backing: renderBacking, zoom: renderZoom), TiledPageLayer.maxScale)
        }
        let fit = renderArea.flatMap { layout?.fit(area: $0) }
        return PageLayer.renderScale(backing: renderBacking, zoom: fit ?? 1)
    }

    /// Notes the content area; a change re-renders live pages (once the size
    /// settles: 0.3 s after the last change on iOS, at the end of a live
    /// resize on the Mac). A return to the committed area drops the pending
    /// one, so A → B → A never commits B.
    private func updateRenderArea(for viewport: Viewport, immediately: Bool) {
        let area = viewport.contentArea()
        // Layout passes at the same pending area (scrolling) keep its timer.
        guard area != renderAreaTask?.area else { return }
        renderAreaTask?.task.cancel()
        renderAreaTask = nil
        #if os(macOS)
        mac.pendingRenderArea = nil
        #endif
        guard area != renderArea else { return }
        #if os(macOS)
        let waits = !immediately && inLiveResize
        #else
        let waits = !immediately
        #endif
        guard waits else {
            commitRenderBase(area: area, duringLayout: true)
            return
        }
        #if os(iOS)
        renderAreaTask = (area, Task { [weak self] in
            try? await Task.sleep(for: .seconds(0.3))
            guard !Task.isCancelled, let self else { return }
            renderAreaTask = nil
            commitRenderBase(area: area)
        })
        #else
        mac.pendingRenderArea = area
        #endif
    }

    /// Applies a new content area and the current backing scale to the
    /// render base: live pages whose scale moves (beyond
    /// `tileDensityTolerance`) get new tiles, drawn over the old ones on
    /// screen. The Mac calls it at the end of a live resize; both call it
    /// when the backing scale changes. Then
    /// the tiles' density is checked as after a scroll: a size change may
    /// have ended after the last one. During a layout pass the pages are
    /// framed afterwards (`refreshPages`), so they just get new tiles.
    func commitRenderBase(area: CGSize? = nil, duringLayout: Bool = false) {
        #if os(macOS)
        let area = area ?? mac.pendingRenderArea ?? renderArea
        mac.pendingRenderArea = nil
        #else
        let area = area ?? renderArea
        #endif
        renderArea = area
        renderBacking = platformBackingScale
        if autoScales { renderZoom = nil }
        let viewport = duringLayout ? nil : platformViewport()
        let visible = viewport?.visible() ?? .null
        for layer in livePageLayers.values {
            let scale = renderScale
            guard abs(scale - layer.renderScale) > layer.renderScale * Self.tileDensityTolerance else { continue }
            let shown = isOnScreen(layer, visible: visible) ? layer.frame.intersection(visible) : .null
            if shown.isNull || shown.isEmpty {
                layer.setRenderScale(scale)
            } else {
                layer.refreshTiles(showing: shown.offsetBy(dx: -layer.frame.minX, dy: -layer.frame.minY), renderScale: scale)
            }
        }
        if let viewport {
            // The backing scale may have changed: the tiles' corners too.
            arrangePages(visible: viewport.visible())
            limitTiles(viewport, settling: true, rebaseZoom: platformIsAnimatingZoom ? nil : viewport.zoom)
        }
    }

    // MARK: - Private

    private func rebuildLayout() {
        for layer in Array(livePageLayers.values) { recycle(layer) }
        startsCentred = true
        renderZoom = nil
        layout = document?.core.layout(horizontal: layoutMode == .horizontal)
        frames = layout?.frames() ?? []
        layoutSize = layout?.size() ?? .zero
        platformLayoutChanged()
    }

    /// Scrolls to a destination now; false when the view can't scroll yet.
    @discardableResult
    private func move(to destination: Destination, animated: Bool) -> Bool {
        guard hasLaidOut, let viewport = platformViewport() else { return false }
        guard let origin = viewport.originFor(destination: destination, centred: startsCentred) else { return true }
        startsCentred = false
        platformScroll(to: origin, animated: animated)
        if !animated { refreshPages() }
        return true
    }

    private func applyPendingJump() {
        guard let pending = pendingJump else { return }
        pendingJump = nil
        if let viewport = platformViewport(), let zoom = pending.zoom.flatMap({ viewport.settledZoom(zoom: $0) }) {
            autoScales = zoom == viewport.fit()
            platformSetZoom(zoom, centeredAt: nil, animated: false)
        }
        if let destination = pending.destination {
            anchor = destination
            if !move(to: destination, animated: false) {
                pendingJump = pending
                pendingJump?.zoom = nil
                return
            }
        }
        pending.completions.forEach { $0() }
    }

    /// An animated zoom from `start` to `end` began. Zooming in, the pages
    /// on screen get tiles for `end` at once, which serve every zoom on the
    /// way (at most at its density there), and keep the old ones (magnified,
    /// drawing nothing more) for what the animation shows (`before`, the
    /// area shown when it started). Zooming out, they get tiles for `end`
    /// too, and keep the old ones only for `before`: the old ones would
    /// otherwise draw every level on the way out, for ever more of the pages
    /// (hundreds of MB from a high zoom), only to make way for new ones at
    /// the end, and then over the cap, with nothing left to show.
    func didStartZoomAnimation(from before: CGRect, zoom start: CGFloat, to end: CGFloat) {
        guard end != start, let viewport = platformViewport() else { return }
        if end > start {
            limitTiles(viewport, settling: true, rebaseZoom: end, alsoShowing: before)
        } else {
            limitTiles(viewport, settling: true, rebaseZoom: end, zoomingOutFrom: before)
        }
    }

    /// Live pages and the current page, after any scroll, zoom or layout.
    private func refreshPages() {
        guard let viewport = platformViewport() else { return }
        if let geometry = acrossGeometry, geometry.size == viewport.size, geometry.insets == viewport.insets {
            acrossShift = viewport.across()
        }
        arrangePages(visible: viewport.visible())
        limitTiles(viewport, settling: true, rebaseZoom: platformIsAnimatingZoom ? nil : viewport.zoom)
        let page = viewport.currentPage(jumpedTo: anchor?.page)
        defer { onMove?() }
        guard page != currentPageIndex else { return }
        currentPageIndex = page
        onPageChange?(page)
    }

    /// Keeps the tiles Core Animation holds near what the screen needs.
    /// - Density: Core Animation draws the level of detail at or above the
    ///   zoom, up to twice the screen's density (four times its pixels), or
    ///   magnifies the base past it. Pages on screen whose tiles for
    ///   `rebaseZoom` (the zoom, unless one is animating) are not at its
    ///   density (within `tileDensityTolerance`) start over with tiles at
    ///   the screen's density for it (during a pinch: only beyond
    ///   `pinchDensitySlack` either way), and the other pages follow
    ///   (`renderZoom`).
    ///   At the fit, the base is the committed fit's (`commitRenderBase`).
    /// - Excess: a page's tiled layer keeps every tile it drew (every level
    ///   zoomed through, every part scrolled past) until it is replaced, so
    ///   when the pages on screen hold over a screenful more than they show,
    ///   the ones holding most start over with fresh tiles.
    /// - Pages off screen keep theirs, nearest first, up to a screenful
    ///   between them.
    /// - All of it within `tileByteCap` (`capTiles`).
    /// Tiles land after the scroll that asked for them, so `settling` looks
    /// again half a second after the last one, and then until what is on
    /// screen is drawn (`requestMissingTiles`).
    /// `zoomingOutFrom`: an animated zoom out began, which showed this when
    /// it started (see `didStartZoomAnimation`).
    private func limitTiles(_ viewport: Viewport, settling: Bool, rebaseZoom: CGFloat?,
                            alsoShowing before: CGRect = .null, zoomingOutFrom start: CGRect? = nil) {
        let backing = platformBackingScale
        let screen = Int(viewport.size.width * backing * viewport.size.height * backing) * 4
        let visible = viewport.visible().union(before)
        let deviceScale = backing * viewport.zoom
        let rebaseScale = rebaseZoom.map { backing * $0 }
        let zoomScale = min(PageLayer.renderScale(backing: backing, zoom: rebaseZoom ?? viewport.zoom), TiledPageLayer.maxScale)
        let densities = platformIsPinching ? (1 / Self.pinchDensitySlack)...Self.pinchDensitySlack
                                           : (1 - Self.tileDensityTolerance)...(1 + Self.tileDensityTolerance)
        // `commitRenderBase` waits for size changes to settle.
        if autoScales, rebaseZoom != nil { renderZoom = nil }
        var rebased = false
        var offscreen: [(distance: CGFloat, layer: PageLayer)] = []
        var extra: [(bytes: Int, shown: CGRect, layer: PageLayer)] = []
        // Pages whose tiles are being replaced too: the zoom moves on while
        // the new ones are drawn, which may take long when the device is busy.
        for layer in livePageLayers.values {
            let shown = isOnScreen(layer, visible: visible) ? layer.frame.intersection(visible) : .null
            if shown.isNull || shown.isEmpty {
                offscreen.append((Self.distance(from: visible, to: layer.frame), layer))
            } else if let tiles = layer.tiles {
                let shown = shown.offsetBy(dx: -layer.frame.minX, dy: -layer.frame.minY)
                let target = autoScales ? renderScale : zoomScale
                // Zooming out, tiles much denser than the end's start over too.
                let stale = rebaseScale.map { !densities.contains(tiles.levelScale(for: $0) / $0) } ?? false
                    || (start != nil && layer.renderScale > 2 * target)
                if stale, abs(target - layer.renderScale) > layer.renderScale * Self.tileDensityTolerance {
                    // Zooming out, what was on screen as it began.
                    let kept = start.map { isOnScreen(layer, visible: $0) ? layer.frame.intersection($0) : .null }
                    if let kept, kept.isNull || kept.isEmpty {
                        layer.setRenderScale(target)
                    } else {
                        layer.refreshTiles(showing: kept?.offsetBy(dx: -layer.frame.minX, dy: -layer.frame.minY) ?? shown,
                                           renderScale: target)
                    }
                    rebased = true
                    continue
                }
                let needed = tiles.bytesNeeded(toShow: shown, deviceScale: deviceScale)
                extra.append((max(tiles.drawnBytes - needed, 0), shown, layer))
            }
        }
        if rebased, let rebaseZoom {
            renderZoom = autoScales ? nil : rebaseZoom
            for (_, layer) in offscreen {
                let scale = renderScale
                if abs(scale - layer.renderScale) > layer.renderScale * Self.tileDensityTolerance {
                    layer.setRenderScale(scale)
                }
            }
        }
        var excess = extra.reduce(0) { $0 + $1.bytes }
        for (bytes, shown, layer) in extra.sorted(by: { $0.bytes > $1.bytes }) where excess > screen {
            layer.refreshTiles(showing: shown)
            excess -= bytes
        }
        var kept = 0
        for (_, layer) in offscreen.sorted(by: { $0.distance < $1.distance }) {
            let bytes = layer.tileBytes
            if kept + bytes <= screen {
                kept += bytes
            } else if bytes > 0 {
                layer.dropTiles()
            }
        }
        capTiles(viewport)
        if tileRefreshTask == nil, livePageLayers.values.contains(where: \.isRefreshingTiles) {
            tileRefreshTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(50))
                    guard let self else { return }
                    let viewport = platformViewport()
                    if let viewport { capTiles(viewport) }
                    let deviceScale = platformBackingScale * (viewport?.zoom ?? 0)
                    let waiting = viewport.map { self.requestMissingTiles($0) } ?? false
                    let pending = livePageLayers.values.filter { layer in
                        let shown = viewport.map {
                            self.isOnScreen(layer, visible: $0.visible()) ? layer.frame.intersection($0.visible()) : .null
                        } ?? .null
                        return !layer.finishRefreshingTiles(
                            showing: shown.offsetBy(dx: -layer.frame.minX, dy: -layer.frame.minY), deviceScale: deviceScale)
                    }
                    // Nothing more coming for what the old tiles still show.
                    if !waiting { pending.forEach { $0.dropRetiringTiles() } }
                    if pending.isEmpty || !waiting {
                        tileRefreshTask = nil
                        // The zoom may have moved on while the tiles were replaced.
                        if let viewport {
                            limitTiles(viewport, settling: false, rebaseZoom: platformIsAnimatingZoom ? nil : viewport.zoom)
                        }
                        return
                    }
                }
            }
        }
        guard settling else { return }
        for layer in livePageLayers.values { layer.tiles?.redrawRequests = 0 }
        tileCheckTask?.cancel()
        tileCheckTask = Task { [weak self] in
            defer { if !Task.isCancelled { self?.tileCheckTask = nil } }
            try? await Task.sleep(for: .seconds(0.5))
            guard !Task.isCancelled, let viewport = self?.platformViewport() else { return }
            self?.limitTiles(viewport, settling: false, rebaseZoom: self?.platformIsAnimatingZoom == true ? nil : viewport.zoom)
            while true {
                guard !Task.isCancelled, let self, let viewport = platformViewport(),
                      requestMissingTiles(viewport) else { return }
                try? await Task.sleep(for: .seconds(0.25))
            }
        }
    }

    /// The parts of the pages on screen their tiles haven't drawn at the
    /// zoom's sharpness: once Core Animation has stopped drawing, the tiles
    /// ask for them again (a tile it never asked for, or whose render failed,
    /// would otherwise stay blank until the page left the screen), up to
    /// `TiledPageLayer.maxRedrawRequests` times. Whether any is still worth
    /// waiting for: false once all is drawn, or once asking again has come
    /// to nothing (a window that draws nothing).
    private func requestMissingTiles(_ viewport: Viewport) -> Bool {
        guard !platformIsAnimatingZoom, !platformIsPinching else { return true }
        let deviceScale = platformBackingScale * viewport.zoom
        var waiting = false
        for layer in livePageLayers.values where isOnScreen(layer, visible: viewport.visible()) {
            guard let tiles = layer.tiles else { continue }
            let shown = layer.frame.intersection(viewport.visible()).offsetBy(dx: -layer.frame.minX, dy: -layer.frame.minY)
            let missing = tiles.missing(in: shown, deviceScale: deviceScale)
            guard !missing.isEmpty else { continue }
            guard tiles.isIdle else {
                waiting = true
                continue
            }
            if tiles.redrawRequests < TiledPageLayer.maxRedrawRequests {
                tiles.redraw(missing)
                waiting = true
            }
        }
        return waiting
    }

    /// The most tile bytes the page layers may hold at once on a screen of
    /// `width` × `height` pixels, however slowly tiles are drawn: twice the
    /// whole tiles covering it (the tiles drawn for the zoom, and those they
    /// replace) and two screenfuls (the pages just off screen, and what the
    /// pages on screen may hold over what they show).
    static func tileByteCap(pixelWidth width: CGFloat, height: CGFloat) -> Int {
        let side = TiledPageLayer.tileSide
        let tiles = (Int((width / side).rounded(.up)) + 1) * (Int((height / side).rounded(.up)) + 1)
        return 2 * tiles * Int(side * side) * 4 + 2 * Int(width * height) * 4
    }

    /// Holds the page layers to `tileByteCap`: tiles land after the zoom
    /// that asked for them, and while a page's new tiles are drawn its old
    /// ones stay. Over the cap, the old tiles kept under new ones go first
    /// (largest first), then the tiles of pages off screen (farthest first).
    private func capTiles(_ viewport: Viewport) {
        let backing = platformBackingScale
        let cap = Self.tileByteCap(pixelWidth: viewport.size.width * backing, height: viewport.size.height * backing)
        var held = livePageLayers.values.reduce(0) { $0 + $1.tileBytes }
        guard held > cap else { return }
        for layer in livePageLayers.values.filter(\.isRefreshingTiles).sorted(by: { $0.tileBytes > $1.tileBytes })
        where held > cap {
            let before = layer.tileBytes
            layer.dropRetiringTiles()
            held -= before - layer.tileBytes
        }
        let visible = viewport.visible()
        let offscreen = livePageLayers.values.filter { !isOnScreen($0, visible: visible) && $0.tileBytes > 0 }
            .sorted { Self.distance(from: visible, to: $0.frame) > Self.distance(from: visible, to: $1.frame) }
        for layer in offscreen where held > cap {
            held -= layer.tileBytes
            layer.dropTiles()
        }
    }

    /// How far apart two rectangles are, along the axis they are farthest apart on.
    private static func distance(from a: CGRect, to b: CGRect) -> CGFloat {
        max(b.minY - a.maxY, a.minY - b.maxY, b.minX - a.maxX, a.minX - b.maxX)
    }

    private func reveal(page: Int, quads: [Quad]) {
        guard !quads.isEmpty else {
            go(toPage: page, addsToHistory: false)
            return
        }
        guard let viewport = platformViewport() else { return }
        #if os(iOS)
        // Clear of the search bar above and the keyboard below.
        let bottom = viewport.size.height * 0.45
        #else
        // Clear of the toolbar and of the window's bottom quarter.
        let bottom = viewport.insets.top + viewport.contentArea().height * 0.75
        #endif
        anchor = nil
        if let origin = viewport.originRevealing(page: page, quads: quads, bottom: bottom) {
            platformScroll(to: origin, animated: true)
        }
    }

    /// Search highlights of live pages whose text is loaded.
    private func refreshHighlights(onPage page: Int? = nil) {
        guard let document else { return }
        let layers = page.map { livePageLayers[$0].map { [$0] } ?? [] } ?? Array(livePageLayers.values)
        for layer in layers {
            let matches = highlights.search?.ranges(page: layer.pageIndex) ?? []
            let text = matches.isEmpty ? nil : document.core.textIfLoaded(page: layer.pageIndex)
            let current = highlights.current.flatMap { $0.page == layer.pageIndex ? $0.range : nil }
            layer.setHighlights(text.map { matches.flatMap($0.quads) } ?? [], current: current.flatMap { text?.quads(range: $0) } ?? [])
        }
    }

    /// Loads the text of the visible pages and one either side (links' labels,
    /// accessibility, selection, highlights), then refreshes what needs it.
    func scheduleTextPrefetch(after delay: TimeInterval) {
        prefetchTask?.cancel()
        prefetchTask = Task { [weak self] in
            if delay > 0 {
                try? await Task.sleep(for: .seconds(delay))
            } else {
                await Task.yield()   // after the layout that asked for it
            }
            guard !Task.isCancelled, let self, let document = self.document else { return }
            var loaded = false
            let pages = self.platformViewport()?.nearbyPages() ?? [self.currentPageIndex]
            for page in pages where document.core.textIfLoaded(page: page) == nil {
                guard (try? await document.text(onPage: page)) != nil,
                      !Task.isCancelled, self.document === document else { continue }
                self.refreshHighlights(onPage: page)
                loaded = true
            }
            if loaded, !Task.isCancelled { self.platformAccessibilityChanged() }
        }
    }
}
