//
//  DocumentView+macOS.swift
//  NightPdf
//

#if os(macOS)
import AppKit
internal import NightPdfCore

/// The Mac document view's stored state (extensions can't add stored
/// properties to `DocumentView`).
@MainActor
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
    var pages: [Int]
    var loaded: Set<Int>
}

/// The scroll view around the pages: runs the document view's layout (its
/// size, insets and the layout's changes all land here; `DocumentView` can't
/// override `layout()`, its `layout` property has that name), and moves
/// what AppKit doesn't: the pages sideways (up and down, in the horizontal
/// layout), and a horizontal one whose row fits the window's height along
/// the row for a mouse wheel's up and down scrolls (its only kind; down goes
/// forward).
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
        var event = event
        if let owner {
            owner.userDidInteract()
            let horizontal = owner.layoutMode == .horizontal
            let wheel = horizontal ? event.scrollingDeltaY : event.scrollingDeltaX
            if wheel != 0, let viewport = owner.platformViewport() {
                let delta = event.hasPreciseScrollingDeltas ? wheel : wheel * DocumentView.keyLine
                var origin = viewport.origin
                if horizontal && (event.hasPreciseScrollingDeltas || !viewport.fitsAcross()) {
                    origin.y -= delta / viewport.zoom
                } else {
                    origin.x -= delta / viewport.zoom
                }
                owner.platformScroll(to: viewport.clamped(origin: origin, centred: false), animated: false)
                if let copy = event.cgEvent?.copy() {
                    let fields: [CGEventField] = horizontal
                        ? [.scrollWheelEventDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventPointDeltaAxis1]
                        : [.scrollWheelEventDeltaAxis2, .scrollWheelEventFixedPtDeltaAxis2, .scrollWheelEventPointDeltaAxis2]
                    for field in fields {
                        copy.setIntegerValueField(field, value: 0)
                    }
                    event = NSEvent(cgEvent: copy) ?? event
                }
            }
        }
        super.scrollWheel(with: event)
    }
}

/// Lets the pages go sideways until only a strip of them is left in the
/// window (in the horizontal layout, up and down: the range
/// `Viewport.clamped` allows), where AppKit would keep them between their
/// own edges.
final class CenteringClipView: NSClipView {
    var isHorizontal = false
    var centresAcross = false

    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        guard let document = documentView, rect.width > 0, rect.height > 0, frame.width > 0 else { return rect }
        // The scroll view's insets are in screen points, the bounds in
        // document points (the clip view's own insets are already divided by
        // the current zoom, not the proposed one).
        let zoom = frame.width / rect.width
        let insets = enclosingScrollView?.contentInsets ?? NSEdgeInsetsZero
        let (length, before, after, content, proposed, current) = isHorizontal
            ? (rect.height, insets.top, insets.bottom, document.frame.height, proposedBounds.origin.y, bounds.minY)
            : (rect.width, insets.left, insets.right, document.frame.width, proposedBounds.origin.x, bounds.minX)
        let area = length * zoom - before - after
        let room = centresAcross ? max(area - content * zoom, 0) / 2 : area - min(dragStrip(), content * zoom, area)
        let across = proposed.isFinite
            ? min(max(proposed, -(before + room) / zoom), content - (length - (after + room) / zoom))
            : current
        if isHorizontal { rect.origin.y = across } else { rect.origin.x = across }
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
        // There is no Edit menu to have these; they go to the pages or the search field.
        if event.type == .keyDown, event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock) == .command,
           let action = ["x": #selector(NSText.cut(_:)), "c": #selector(NSText.copy(_:)), "v": #selector(NSText.paste(_:)),
                         "a": #selector(NSText.selectAll(_:))][event.charactersIgnoringModifiers?.lowercased()],
           NSApp.sendAction(action, to: nil, from: self) {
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
        refreshSelectionLayers()
    }

    /// What is on screen. nil while the content doesn't have the layout's
    /// size yet (a layout pass is due). Doesn't need a window.
    func platformViewport() -> Viewport? {
        guard document != nil, mac.isLayingOut || mac.contentView.frame.size == layoutSize else { return nil }
        let clip = mac.clipView
        let insets = mac.scrollView.contentInsets
        return makeViewport(zoom: mac.scrollView.magnification, origin: clip.bounds.origin, size: clip.frame.size,
                            insets: Insets(top: insets.top, left: insets.left, bottom: insets.bottom, right: insets.right))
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
            let visible = platformViewport()?.unobscured() ?? clip.documentVisibleRect
            point = CGPoint(x: visible.midX, y: visible.midY)
        }
        if animated, window?.isVisible == true {
            let start = scrollView.magnification, before = platformViewport()?.visible() ?? .null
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

    /// Keeps the pages in the middle across, where scrolling moves them otherwise.
    var isCentreLocked: Bool {
        get { mac.clipView.centresAcross }
        set {
            guard newValue != mac.clipView.centresAcross else { return }
            mac.clipView.centresAcross = newValue
            if newValue { platformScroll(to: mac.clipView.bounds.origin, animated: true) }
        }
    }

    /// Whether the pages were dragged clearly away from the middle.
    var isOffCentre: Bool {
        !isCentreLocked && platformViewport()?.isOffCentre() == true
    }

    /// `layout` (or `layoutMode`) changed: the next layout pass resizes the
    /// content and applies it.
    func platformLayoutChanged() {
        let horizontal = layoutMode == .horizontal
        mac.clipView.isHorizontal = horizontal
        mac.scrollView.verticalScrollElasticity = horizontal ? .automatic : .allowed
        mac.scrollView.horizontalScrollElasticity = horizontal ? .allowed : .automatic
        mac.scrollView.needsLayout = true
    }

    /// The selected text; nil when nothing (or only whitespace) is selected.
    var selectedText: String? {
        selectionText(loadingMissing: false)
    }

    func clearSelection() {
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
        refreshSelectionLayers()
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
            if mac.contentView.frame.size != layoutSize {
                mac.contentView.setFrameSize(layoutSize)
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

    /// Scrollers along the pages, and across them once zoomed in past the
    /// fit (up to the fit the pages move across without one; at the fit,
    /// rounding would make AppKit show one whose knob fills its track).
    private func updateScrollers() {
        guard let viewport = platformViewport() else { return }
        let horizontal = layoutMode == .horizontal
        let wide = horizontal || !viewport.fitsAcross()
        let tall = !horizontal || !viewport.fitsAcross()
        let scrollView = mac.scrollView
        if scrollView.hasHorizontalScroller != wide { scrollView.hasHorizontalScroller = wide }
        if scrollView.hasVerticalScroller != tall { scrollView.hasVerticalScroller = tall }
    }

    /// The magnifications pinching may reach, around the current fit.
    private func updateZoomRange(including zoom: CGFloat? = nil) {
        guard let limits = platformViewport()?.zoomLimits() else { return }
        mac.scrollView.minMagnification = min(limits.lowest, zoom ?? .infinity)
        mac.scrollView.maxMagnification = max(limits.highest, zoom ?? 0)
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

    /// Arrow keys: a line up or down; in the horizontal layout, along the
    /// row when it fits the view's height.
    func keyScroll(lines: CGFloat) {
        guard let viewport = platformViewport() else { return }
        userDidInteract()
        var origin = viewport.origin
        let step = lines * Self.keyLine / viewport.zoom
        if layoutMode == .horizontal, viewport.fitsAcross() {
            origin.x += step
        } else {
            origin.y += step
        }
        platformScroll(to: viewport.clamped(origin: origin, centred: false), animated: false)
    }

    /// Page Up/Down and Space: a screenful less a line.
    func keyPage(forward: Bool) {
        guard let viewport = platformViewport() else { return }
        userDidInteract()
        platformScroll(to: viewport.originStepping(forward: forward, overlap: Self.keyLine), animated: false)
    }

    /// Left and right arrows: scroll sideways.
    func keySideways(forward: Bool) {
        guard let viewport = platformViewport() else { return }
        userDidInteract()
        var origin = viewport.origin
        origin.x += (forward ? 1 : -1) * Self.keyLine / viewport.zoom
        platformScroll(to: viewport.clamped(origin: origin, centred: false), animated: false)
    }

    /// Home and End: the document's start or end.
    func keyEnd(atStart: Bool) {
        guard let document, document.pageCount > 0 else { return }
        userDidInteract()
        guard let viewport = platformViewport() else { return }
        platformScroll(to: atStart ? viewport.start() : viewport.end(), animated: false)
    }

    // MARK: - Window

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
                        self.refreshSelectionLayers()
                    }
                }
            })
        }
        mac.appObservers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            // The reader saves its place and lets go (`onClose`), then the pages,
            // their tiles and the document go at once: SwiftUI and AppKit may keep
            // a closed window, and so this view, for a long while.
            MainActor.assumeIsolated {
                guard let self else { return }
                self.onSceneActivity?(false)
                self.onClose?()
                self.document = nil
                CATransaction.flush()
            }
        })
        refreshSelectionLayers()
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
