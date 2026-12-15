//
//  DocumentView+macOS.swift
//  NightPdf
//

#if os(macOS)
import AppKit

/// The Mac document view's stored state (extensions can't add stored
/// properties to `DocumentView`).
final class MacState {
    /// A content area waiting for the size to settle before it becomes the
    /// render base (`DocumentView.commitRenderBase()`).
    var pendingRenderArea: CGSize?

    let scrollView = DocumentScrollView()
    let clipView = CenteringClipView()
    /// The pages' layers are sublayers of its (flipped) layer.
    let contentView = DocumentContentView()

    /// Inside our own layout pass, where the geometry may be read and set.
    var isLayingOut = false
    /// The content area at the last layout, to notice size changes.
    var lastArea: CGSize?
    /// Set while a size change settles: animated size changes (the sidebar,
    /// the window's zoom button) count as live, so tiles aren't re-rendered
    /// for every frame of the animation.
    var settleTask: Task<Void, Never>?
    var appObservers: [NSObjectProtocol] = []
    /// Animated zooms in progress (zoom commands).
    var zoomAnimations = 0
    /// A magnify gesture is in progress.
    var isMagnifying = false
    /// The system's memory warnings (`releaseMemory`), until the view goes.
    nonisolated let memoryPressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical],
                                                                              queue: .main)

    deinit {
        memoryPressure.cancel()
    }

    /// Paged layout: how far the reader has pushed past the page's top or
    /// bottom in the current scroll gesture, and whether it already turned.
    var edgePush: CGFloat = 0
    var turnedInGesture = false

    // Selection (TextSelection+macOS.swift)
    var selection: MacTextSelection?
    var press: MousePress?
    /// Where Copy writes; tests use a private one.
    var pasteboard = NSPasteboard.general
    /// Tests stand in for a display with another scale.
    var backingScale: CGFloat?
    var copyTask: Task<Void, Never>?
    var debugSelectionDone = false

    // Accessibility (PageAccessibility+macOS.swift)
    var accessibilityElements: [PageAccessibilityElement] = []
    /// What the elements were made for.
    var accessibilityKey: AccessibilityKey?
    var accessibilityNotice: Task<Void, Never>?
}

/// The document and pages the accessibility elements are for, and which of
/// those pages' text was loaded when VoiceOver last heard of a change.
struct AccessibilityKey {
    weak var document: HayroDocument?
    var pages: ClosedRange<Int>
    var loaded: Set<Int>
}

/// The scroll view around the pages: runs the document view's layout (its
/// size, insets and the layout's changes all land here; `DocumentView` can't
/// override `layout()`, its `layout` property has that name), lets the
/// paged layout turn pages with the trackpad, and moves a continuous
/// document narrower than the window sideways, which AppKit doesn't.
final class DocumentScrollView: NSScrollView {
    weak var owner: DocumentView?

    override func layout() {
        super.layout()
        owner?.layOutPages()
    }

    override func tile() {
        super.tile()
        owner?.layOutPages()
    }

    override func scrollWheel(with event: NSEvent) {
        if let owner {
            owner.userDidInteract()
            if owner.handlePagedScroll(event) { return }
            if owner.layoutMode == .continuous, event.scrollingDeltaX != 0, let viewport = owner.platformViewport(),
               viewport.isUsable,
               viewport.layout.size.width * viewport.zoom
                   < viewport.size.width - viewport.insets.left - viewport.insets.right - 0.5 {
                let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaX
                                                            : event.scrollingDeltaX * DocumentView.keyLine
                var origin = viewport.origin
                origin.x -= delta / viewport.zoom
                owner.platformScroll(to: viewport.clamped(origin), animated: false)
            }
        }
        super.scrollWheel(with: event)
    }
}

/// Lets pages narrower than the window sit anywhere from its left side to
/// its right in the continuous layout (the range `Viewport.clamped`
/// allows), and in the paged layout centres a page that fits the window's
/// width or height (leaving the layout's margins out), where AppKit would
/// pin them to the top-left.
final class CenteringClipView: NSClipView {
    var centersPage = false

    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        guard let document = documentView, rect.width > 0, rect.height > 0, frame.width > 0 else { return rect }
        // The scroll view's insets are in screen points, the bounds in
        // document points (the clip view's own insets are already divided by
        // the current zoom, not the proposed one).
        let zoom = frame.width / rect.width
        let insets = enclosingScrollView?.contentInsets ?? NSEdgeInsetsZero
        let width = rect.width - (insets.left + insets.right) / zoom
        let slack = width - document.frame.width
        // At the fit the document is as wide as the view, give or take
        // rounding, which mustn't leave it a sliver to scroll sideways.
        if slack >= -0.5 / zoom {
            let centre = -insets.left / zoom - slack / 2
            let reach = !centersPage && slack > 0.5 / zoom ? slack / 2 : 0
            rect.origin.x = min(max(proposedBounds.origin.x, centre - reach), centre + reach)
        }
        let height = rect.height - (insets.top + insets.bottom) / zoom
        let page = document.frame.height - DocumentLayout.topMargin - DocumentLayout.bottomMargin
        if centersPage, page <= height + 0.5 / zoom {
            rect.origin.y = DocumentLayout.topMargin + page / 2 - height / 2 - insets.top / zoom
        }
        return rect
    }
}

/// The scroll view's document: as large as the layout, flipped so the page
/// layers' frames are the layout's (y down). Takes the keyboard, the mouse
/// (selection, links) and accessibility.
final class DocumentContentView: NSView {
    weak var owner: DocumentView?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
                                       owner: self))
    }

    override func cursorUpdate(with event: NSEvent) {
        owner?.updateCursor(event)
    }

    override func mouseMoved(with event: NSEvent) {
        owner?.updateCursor(event)
    }

    // MARK: Keys

    override func keyDown(with event: NSEvent) {
        // Space and Shift-Space read on by a screenful, like Preview.
        if event.charactersIgnoringModifiers == " ",
           event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            owner?.keyPage(forward: !event.modifierFlags.contains(.shift))
            return
        }
        interpretKeyEvents([event])
    }

    override func moveUp(_ sender: Any?) { owner?.keyScroll(lines: -1) }
    override func moveDown(_ sender: Any?) { owner?.keyScroll(lines: 1) }
    override func moveLeft(_ sender: Any?) { owner?.keySideways(forward: false) }
    override func moveRight(_ sender: Any?) { owner?.keySideways(forward: true) }
    override func scrollLineUp(_ sender: Any?) { owner?.keyScroll(lines: -1) }
    override func scrollLineDown(_ sender: Any?) { owner?.keyScroll(lines: 1) }
    override func scrollPageUp(_ sender: Any?) { owner?.keyPage(forward: false) }
    override func scrollPageDown(_ sender: Any?) { owner?.keyPage(forward: true) }
    override func pageUp(_ sender: Any?) { owner?.keyPage(forward: false) }
    override func pageDown(_ sender: Any?) { owner?.keyPage(forward: true) }
    override func scrollToBeginningOfDocument(_ sender: Any?) { owner?.keyEnd(atStart: true) }
    override func scrollToEndOfDocument(_ sender: Any?) { owner?.keyEnd(atStart: false) }
    override func moveToBeginningOfDocument(_ sender: Any?) { owner?.keyEnd(atStart: true) }
    override func moveToEndOfDocument(_ sender: Any?) { owner?.keyEnd(atStart: false) }
    override func cancelOperation(_ sender: Any?) { owner?.clearSelection() }

    /// ⌘= zooms in as well as ⌘+ (the View menu's shortcut), as in Preview:
    /// on most keyboards + is a shifted =.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, event.charactersIgnoringModifiers == "=",
           event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
            owner?.zoomIn()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func smartMagnify(with event: NSEvent) {
        guard let owner else { return super.smartMagnify(with: event) }
        owner.userDidInteract()
        owner.toggleZoom(at: owner.viewPoint(forWindowPoint: event.locationInWindow))
    }
}

// The hooks DocumentView.swift calls, and the AppKit side of scrolling,
// zooming, keys and window activity.
extension DocumentView {
    /// Lines scrolled by the arrow keys, and kept from the last screen by
    /// Page Down, in screen points.
    static let keyLine: CGFloat = 40
    /// Paged layout: how far past a page's edge a scroll gesture must push to
    /// turn the page, in screen points.
    static let pageTurnPush: CGFloat = 60

    /// Once, from `init(frame:)`: builds the view hierarchy.
    func platformInstall() {
        wantsLayer = true
        let scrollView = mac.scrollView, clipView = mac.clipView, content = mac.contentView
        scrollView.owner = self
        content.owner = self
        scrollView.frame = bounds
        scrollView.autoresizingMask = [.width, .height]
        scrollView.contentView = clipView
        scrollView.documentView = content
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.allowsMagnification = true
        scrollView.automaticallyAdjustsContentInsets = true
        scrollView.drawsBackground = true
        platformPageColorsChanged()
        scrollView.verticalScrollElasticity = .allowed
        scrollView.horizontalScrollElasticity = .automatic
        clipView.postsBoundsChangedNotifications = true
        content.wantsLayer = true
        content.layerContentsRedrawPolicy = .never
        addSubview(scrollView)

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(clipViewBoundsDidChange), name: NSView.boundsDidChangeNotification,
                           object: clipView)
        center.addObserver(self, selector: #selector(userWillScroll), name: NSScrollView.willStartLiveScrollNotification,
                           object: scrollView)
        center.addObserver(self, selector: #selector(userWillMagnify), name: NSScrollView.willStartLiveMagnifyNotification,
                           object: scrollView)
        center.addObserver(self, selector: #selector(userDidMagnify), name: NSScrollView.didEndLiveMagnifyNotification,
                           object: scrollView)
        installAccessibility()

        mac.memoryPressure.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.releaseMemory() }
        }
        mac.memoryPressure.resume()
    }

    /// Light or night pages: the canvas, the scrollers and the selection
    /// follow.
    func platformPageColorsChanged() {
        mac.scrollView.backgroundColor = Self.canvasColor(night: invertsPages)
        mac.scrollView.scrollerKnobStyle = invertsPages ? .light : .dark
        updateSelectionColor()
    }

    /// What is on screen: the whole document in scrolling layouts, the
    /// current page (`layout` is that page alone) in the paged one. nil while
    /// the content doesn't have the layout's size yet (a layout pass is due).
    /// Doesn't need a window.
    func platformViewport() -> Viewport? {
        guard document != nil, mac.isLayingOut || mac.contentView.frame.size == layout.size else { return nil }
        let clip = mac.clipView
        let insets = mac.scrollView.contentInsets
        return makeViewport(zoom: mac.scrollView.magnification, origin: clip.bounds.origin, size: clip.frame.size,
                            insets: (insets.top, insets.left, insets.bottom, insets.right))
    }

    /// Scrolls so `origin` (a document point of `layout`) is at the top-left.
    func platformScroll(to origin: CGPoint, animated: Bool) {
        guard origin.x.isFinite, origin.y.isFinite else { return }
        let clip = mac.clipView
        let target = clip.constrainBoundsRect(NSRect(origin: origin, size: clip.bounds.size)).origin
        if animated, window?.isVisible == true {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2
                clip.animator().setBoundsOrigin(target)
            } completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.mac.scrollView.reflectScrolledClipView(self.mac.clipView)
                }
            }
        } else {
            clip.scroll(to: target)
            mac.scrollView.reflectScrolledClipView(clip)
        }
    }

    /// Sets the magnification, keeping `viewPoint` (or the middle of what is
    /// shown) in place.
    func platformSetZoom(_ zoom: CGFloat, centeredAt viewPoint: CGPoint?, animated: Bool) {
        guard zoom.isFinite, zoom > 0 else { return }
        let scrollView = mac.scrollView, clip = mac.clipView
        updateZoomRange(including: zoom)
        let point: CGPoint
        if let viewPoint {
            point = documentPoint(forViewPoint: viewPoint)
        } else {
            let visible = clip.documentVisibleRect
            point = CGPoint(x: visible.midX, y: visible.midY)
        }
        if animated, window?.isVisible == true {
            let start = scrollView.magnification, before = platformViewport()?.visible ?? .null
            mac.zoomAnimations += 1
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.25
                scrollView.animator().setMagnification(zoom, centeredAt: point)
            } completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.mac.zoomAnimations -= 1
                    self.didScroll()
                }
            }
            didStartZoomAnimation(from: before, zoom: start, to: zoom)
        } else {
            scrollView.setMagnification(zoom, centeredAt: point)
        }
    }

    /// `layout` (or `layoutMode`) changed: the next layout pass resizes the
    /// content and applies it.
    func platformLayoutChanged() {
        mac.clipView.centersPage = layoutMode == .paged
        mac.scrollView.needsLayout = true
    }

    /// Paged layout: shows a page, from its top (or with `fromEnd`, its
    /// bottom: turning back by scrolling up), keeping a chosen zoom.
    func platformShowPage(_ page: Int, animated: Bool) {
        showPage(page, fromEnd: false)
    }

    var platformSelectedText: String? {
        selectionText(loadingMissing: false)
    }

    func platformClearSelection() {
        setSelection(nil)
    }

    /// The loaded text or the pages on screen changed.
    func platformAccessibilityChanged() {
        refreshSelectionLayers()
        rebuildAccessibilityElements()
    }

    var platformBackingScale: CGFloat {
        mac.backingScale ?? window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    }

    var platformIsAnimatingZoom: Bool {
        mac.zoomAnimations > 0
    }

    var platformIsPinching: Bool {
        mac.isMagnifying
    }

    /// The layer `arrangePages` puts page layers in (the flipped document
    /// view's).
    var platformContainerLayer: CALayer? {
        mac.contentView.layer
    }

    @objc private func clipViewBoundsDidChange(_ notification: Notification) {
        didScroll()
        if !mac.isLayingOut { updateScrollers() }
    }

    @objc private func userWillScroll(_ notification: Notification) {
        userDidInteract()
    }

    @objc private func userWillMagnify(_ notification: Notification) {
        mac.isMagnifying = true
        userWillZoom()
    }

    @objc private func userDidMagnify(_ notification: Notification) {
        mac.isMagnifying = false
        didEndZooming()
    }

    // MARK: - Layout

    /// Animated size changes count as live resizes (see `MacState.settleTask`).
    override var inLiveResize: Bool {
        super.inLiveResize || mac.settleTask != nil
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        if mac.settleTask == nil { commitRenderBase() }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        commitRenderBase()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateSelectionColor()
    }

    /// Every layout pass: sizes the content to the layout, then the shared
    /// `didLayout()` (pending jumps, refit, pages on screen). Again if the
    /// pass itself changed the geometry: a scroller that appears takes width
    /// from the view, so the fit changes.
    func layOutPages() {
        guard !mac.isLayingOut, document != nil else { return }
        mac.isLayingOut = true
        defer { mac.isLayingOut = false }
        if let last = mac.lastArea, last != contentArea, !super.inLiveResize {
            mac.settleTask?.cancel()
            mac.settleTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(0.3))
                guard !Task.isCancelled, let self else { return }
                self.mac.settleTask = nil
                if !self.inLiveResize { self.commitRenderBase() }
            }
        }
        for _ in 0..<3 {
            let geometry = scrollGeometry
            if mac.contentView.frame.size != layout.size {
                mac.contentView.setFrameSize(layout.size)
            }
            updateZoomRange()
            didLayout()
            updateScrollers()
            if scrollGeometry == geometry { break }
        }
        mac.lastArea = contentArea
        applyDebugSelectionIfNeeded()
    }

    /// The view's size less the bars over it, in screen points.
    private var contentArea: CGSize {
        let size = mac.clipView.frame.size, insets = mac.scrollView.contentInsets
        return CGSize(width: size.width - insets.left - insets.right, height: size.height - insets.top - insets.bottom)
    }

    private var scrollGeometry: [CGFloat] {
        let size = mac.clipView.frame.size, insets = mac.scrollView.contentInsets
        return [size.width, size.height, insets.top, insets.left, insets.bottom, insets.right]
    }

    /// Scrollers only where there is somewhere to scroll: sideways once
    /// zoomed in past the fit (at the fit, rounding would make AppKit show
    /// one whose knob fills its track), and in the paged layout up and down
    /// only for a page taller than the view.
    private func updateScrollers() {
        guard let viewport = platformViewport(), viewport.isUsable else { return }
        let area = contentArea
        let wide = layout.size.width * viewport.zoom > area.width + 0.5
        let page = layout.size.height - DocumentLayout.topMargin - DocumentLayout.bottomMargin
        let tall = layoutMode != .paged || page * viewport.zoom > area.height + 0.5
        let scrollView = mac.scrollView
        if scrollView.hasHorizontalScroller != wide { scrollView.hasHorizontalScroller = wide }
        if scrollView.hasVerticalScroller != tall { scrollView.hasVerticalScroller = tall }
    }

    /// The magnifications pinching may reach, around the current fit.
    private func updateZoomRange(including zoom: CGFloat? = nil) {
        guard let fit = platformViewport()?.fit else { return }
        let range = Self.zoomRange(fit: fit)
        mac.scrollView.minMagnification = min(range.lowerBound, zoom ?? .infinity)
        mac.scrollView.maxMagnification = max(range.upperBound, zoom ?? 0)
    }

    // MARK: - Points

    /// A window point as a point of this view's viewport: screen points from
    /// the top-left of the scrolled area, as `link(at:)` and `toggleZoom(at:)`
    /// take them.
    func viewPoint(forWindowPoint point: NSPoint) -> CGPoint {
        let clip = mac.clipView
        let document = mac.contentView.convert(point, from: nil)
        let zoom = mac.scrollView.magnification
        return CGPoint(x: (document.x - clip.bounds.minX) * zoom, y: (document.y - clip.bounds.minY) * zoom)
    }

    /// A viewport point as a point of the content view (the layout's
    /// document points).
    func documentPoint(forViewPoint point: CGPoint) -> CGPoint {
        let clip = mac.clipView
        let zoom = mac.scrollView.magnification
        return CGPoint(x: clip.bounds.minX + point.x / zoom, y: clip.bounds.minY + point.y / zoom)
    }

    // MARK: - Keys

    /// Arrow keys: a line up or down.
    func keyScroll(lines: CGFloat) {
        guard let viewport = platformViewport(), viewport.isUsable else { return }
        userDidInteract()
        var origin = viewport.origin
        origin.y += lines * Self.keyLine / viewport.zoom
        platformScroll(to: viewport.clamped(origin), animated: false)
    }

    /// Page Up/Down and Space: a screenful less a line; the paged layout
    /// turns the page once its end is shown.
    func keyPage(forward: Bool) {
        guard let viewport = platformViewport(), viewport.isUsable else { return }
        userDidInteract()
        let step = max(viewport.unobscured.height - Self.keyLine / viewport.zoom, viewport.unobscured.height / 2)
        var origin = viewport.origin
        origin.y += forward ? step : -step
        if layoutMode == .paged, isAtPageEdge(down: forward) {
            turnPage(forward: forward)
            return
        }
        platformScroll(to: viewport.clamped(origin), animated: false)
    }

    /// Left and right arrows: turn pages in the paged layout, else scroll
    /// sideways when zoomed in.
    func keySideways(forward: Bool) {
        if layoutMode == .paged {
            turnPage(forward: forward)
            return
        }
        guard let viewport = platformViewport(), viewport.isUsable else { return }
        userDidInteract()
        var origin = viewport.origin
        origin.x += (forward ? 1 : -1) * Self.keyLine / viewport.zoom
        platformScroll(to: viewport.clamped(origin), animated: false)
    }

    /// Home and End: the document's start or end (paged: the first or last page).
    func keyEnd(atStart: Bool) {
        guard let document, document.pageCount > 0 else { return }
        userDidInteract()
        if layoutMode == .paged {
            showPage(atStart ? 0 : document.pageCount - 1, fromEnd: false)
            return
        }
        guard let viewport = platformViewport(), viewport.isUsable else { return }
        let y: CGFloat = atStart ? -.greatestFiniteMagnitude : .greatestFiniteMagnitude
        platformScroll(to: viewport.clamped(CGPoint(x: viewport.origin.x, y: y)), animated: false)
    }

    // MARK: - Paged layout

    /// Shows a page of the paged layout: its top, or its bottom when going
    /// back by scrolling up past a page's top.
    func showPage(_ page: Int, fromEnd: Bool) {
        guard layoutMode == .paged, let document, page >= 0, page < document.pageCount else { return }
        setPagedLayoutPage(page)
        let wasLayingOut = mac.isLayingOut
        mac.isLayingOut = true
        defer { mac.isLayingOut = wasLayingOut }
        if mac.contentView.frame.size != layout.size {
            mac.contentView.setFrameSize(layout.size)
        }
        guard let viewport = platformViewport(), viewport.isUsable, let fit = viewport.fit else { return }
        updateZoomRange()
        let range = Self.zoomRange(fit: fit)
        let zoom = autoScales ? fit : min(max(viewport.zoom, range.lowerBound), range.upperBound)
        if abs(zoom - viewport.zoom) > zoom * 0.0001 {
            mac.scrollView.magnification = zoom
        }
        guard let shown = platformViewport(), shown.isUsable else { return }
        let start = CGPoint(x: -.greatestFiniteMagnitude, y: fromEnd ? .greatestFiniteMagnitude : -.greatestFiniteMagnitude)
        platformScroll(to: shown.clamped(start), animated: false)
        didScroll()
    }

    /// Whether the paged layout's page can't scroll further down (or up).
    private func isAtPageEdge(down: Bool) -> Bool {
        let clip = mac.clipView
        var beyond = clip.bounds
        beyond.origin.y += down ? layout.size.height : -layout.size.height
        let landed = clip.constrainBoundsRect(beyond).origin.y
        return abs(landed - clip.bounds.minY) < 0.5 / mac.scrollView.magnification
    }

    func turnPage(forward: Bool, fromEnd: Bool = false) {
        guard let document else { return }
        let page = currentPageIndex + (forward ? 1 : -1)
        guard page >= 0, page < document.pageCount else { return }
        userDidInteract()
        showPage(page, fromEnd: fromEnd)
    }

    /// The paged layout's trackpad gestures: a horizontal swipe turns the
    /// page; scrolling on past the top or bottom of the page by
    /// `pageTurnPush` turns it too (not momentum, so a fling stops at the
    /// page's end). True when the event was used up.
    func handlePagedScroll(_ event: NSEvent) -> Bool {
        guard layoutMode == .paged, let document, let viewport = platformViewport(), viewport.isUsable else { return false }
        if event.phase == .began {
            mac.edgePush = 0
            mac.turnedInGesture = false
        }
        let fitsWidth = layout.size.width * viewport.zoom <= viewport.size.width - viewport.insets.left - viewport.insets.right + 0.5
        if event.phase == .began, fitsWidth, NSEvent.isSwipeTrackingFromScrollEventsEnabled,
           abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) {
            let page = currentPageIndex
            event.trackSwipeEvent(options: [.lockDirection, .clampGestureAmount],
                                  dampenAmountThresholdMin: page < document.pageCount - 1 ? -1 : 0,
                                  max: page > 0 ? 1 : 0) { [weak self] amount, phase, _, _ in
                MainActor.assumeIsolated {
                    // Fingers moving right (positive) go back, as in Safari.
                    guard phase == .ended, amount != 0, let self, self.currentPageIndex == page else { return }
                    self.turnPage(forward: amount < 0)
                }
            }
            mac.turnedInGesture = true
            return true
        }
        guard event.momentumPhase.isEmpty, !mac.turnedInGesture, event.scrollingDeltaY != 0 else { return false }
        let up = event.scrollingDeltaY > 0
        guard isAtPageEdge(down: !up) else {
            mac.edgePush = 0
            return false
        }
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * Self.keyLine
        mac.edgePush += abs(delta)
        if mac.edgePush >= Self.pageTurnPush {
            mac.edgePush = 0
            mac.turnedInGesture = !event.phase.isEmpty
            turnPage(forward: !up, fromEnd: up)
            return true
        }
        return false
    }

    // MARK: - Window

    /// The reader saves its place and lets go (`onClose`), then the pages,
    /// their tiles and the document go at once: SwiftUI and AppKit may keep
    /// a closed window, and so this view, for a long while.
    private func windowWillClose() {
        onSceneActivity?(false)
        onClose?()
        document = nil
        CATransaction.flush()
    }

    /// Sheets and other windows take key status, so it's the app's activity
    /// that counts, not the window's; otherwise opening the contents would
    /// save the position as if the reader had left.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        mac.appObservers.forEach(NotificationCenter.default.removeObserver)
        mac.appObservers = []
        guard let window else { return }
        // Core Animation's tile bitmaps take the window's colour space (on a
        // wide-gamut screen, Display P3); hayro renders straight into them
        // only when they are sRGB, as its pixels are.
        if window.colorSpace != .sRGB { window.colorSpace = .sRGB }
        onSceneActivity?(NSApp.isActive)
        let changes: [(Notification.Name, AnyObject?, Bool?)] = [
            (NSApplication.didBecomeActiveNotification, nil, true),
            (NSApplication.willResignActiveNotification, nil, false),
            (NSApplication.willTerminateNotification, nil, false),
            (NSWindow.didBecomeKeyNotification, window, nil),
            (NSWindow.didResignKeyNotification, window, nil),
        ]
        for (name, object, isActive) in changes {
            mac.appObservers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if let isActive {
                        self.onSceneActivity?(isActive)
                    } else {
                        self.updateSelectionColor()
                    }
                }
            })
        }
        mac.appObservers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.windowWillClose() }
        })
        updateSelectionColor()
        registerServices()
        // The pages take the keyboard unless something else has it.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let window = self.window, window.firstResponder === window else { return }
                window.makeFirstResponder(self.mac.contentView)
            }
        }
    }
}
#endif
