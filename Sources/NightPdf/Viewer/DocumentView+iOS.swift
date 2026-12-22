//
//  DocumentView+iOS.swift
//  NightPdf
//

#if os(iOS)
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// The iOS document view's stored state (extensions can't add stored
/// properties to `DocumentView`).
@MainActor
final class IOSState {
    let scrollView = ZoomingScrollView()
    let touchObserver = TouchObserver()
    /// The window's scene activity and its text fields' editing.
    var windowObservers: [NSObjectProtocol] = []
    let singleTap = UITapGestureRecognizer()
    let doubleTap = UITapGestureRecognizer()
    /// Above zero while our own code moves a scroll view: its callbacks are
    /// not the reader's doing, and half-set geometry mustn't be read.
    var callbackSuppression = 0
    /// Animated zooms in flight; pages are arranged for them up front.
    var zoomAnimations = 0
    var isLayingOut = false
    var lastBoundsSize: CGSize = .zero
    /// The safe area while the view was last in a window; a view that has
    /// left its window still reads its position with the bars it had.
    var lastSafeInsets: UIEdgeInsets = .zero
    /// The reading destination after the last scroll or layout, read before
    /// the next size change moves anything.
    var settledDestination: PageDestination?
    /// Where the scroll the last arrow key started ends; nil once it has.
    var keyScrollTarget: CGPoint?
    let accessibility = PageAccessibility()
    let sidebarTouches = SidebarTouches()
    /// The text selection, over the scroll view's zoomed content.
    var selectionView: TextSelectionView?
}

// MARK: - Hooks for DocumentView.swift

extension DocumentView {
    /// Once, from `init(frame:)`: builds the view hierarchy.
    func platformInstall() {
        backgroundColor = Self.canvasColor
        clipsToBounds = true
        isAccessibilityElement = false
        accessibilityIdentifier = "document"
        accessibilityLabel = "Document"
        accessibilityContainerType = .semanticGroup

        let scrollView = ios.scrollView
        scrollView.delegate = self
        scrollView.scrollsToTop = true
        scrollView.allowsKeyboardScrolling = true
        scrollView.topEdgeEffect.isHidden = true
        addSubview(scrollView)

        ios.doubleTap.numberOfTapsRequired = 2
        ios.doubleTap.addTarget(self, action: #selector(handleDoubleTap(_:)))
        ios.singleTap.addTarget(self, action: #selector(handleSingleTap(_:)))
        ios.singleTap.require(toFail: ios.doubleTap)
        for gesture in [ios.doubleTap, ios.singleTap] {
            gesture.delegate = self
            addGestureRecognizer(gesture)
        }

        let selection = TextSelectionView(owner: self)
        ios.selectionView = selection
        // A single tap is ours (clear the selection, follow a link, toggle the
        // bars); the selection's own single taps get only the taps ours turns
        // down: those on the selection, where the system shows or hides its
        // menu. Its presses and drags come before our tap; a double tap zooms
        // and never selects a word.
        let required = selection.interaction.gesturesForFailureRequirements
        for gesture in Set(required + (selection.gestureRecognizers ?? [])) {
            switch (gesture as? UITapGestureRecognizer)?.numberOfTapsRequired {
            case 1: gesture.require(toFail: ios.singleTap)
            case 2: gesture.require(toFail: ios.doubleTap)
            case nil where required.contains(gesture): ios.singleTap.require(toFail: gesture)
            default: break
            }
        }
        addInteraction(UIPointerInteraction(delegate: self))

        registerForTraitChanges([UITraitDisplayScale.self]) { (view: DocumentView, _: UITraitCollection) in
            view.commitRenderBase()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(didReceiveMemoryWarning),
                                               name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
    }

    @objc private func didReceiveMemoryWarning() {
        releaseMemory()
    }

    /// What is on screen. nil while the view can't scroll (no size, no
    /// document). Doesn't need a window.
    func platformViewport() -> Viewport? {
        let scrollView = ios.scrollView
        guard scrollView.bounds.width > 0, scrollView.bounds.height > 0 else { return nil }
        let zoom = scrollView.zoomScale
        let insets = scrollView.obscured
        return makeViewport(zoom: zoom,
                            origin: CGPoint(x: scrollView.contentOffset.x / zoom, y: scrollView.contentOffset.y / zoom),
                            size: scrollView.bounds.size,
                            insets: (insets.top, insets.left, insets.bottom, insets.right))
    }

    /// Scrolls so `origin` (a document point of `layout`) is at the top-left.
    func platformScroll(to origin: CGPoint, animated: Bool) {
        guard origin.x.isFinite, origin.y.isFinite else { return }
        let scrollView = ios.scrollView
        ios.keyScrollTarget = nil
        let zoom = scrollView.zoomScale
        let offset = scrollView.clampedOffset(CGPoint(x: origin.x * zoom, y: origin.y * zoom))
        if animated {
            scrollView.setContentOffset(offset, animated: true)
        } else {
            withoutScrollCallbacks { scrollView.setContentOffset(offset, animated: false) }
            noteScrolled()
        }
    }

    /// Sets the zoom, keeping `viewPoint` (or the middle of the unobscured
    /// area) in place. Doesn't decide `autoScales`: the shared code does.
    func platformSetZoom(_ zoom: CGFloat, centeredAt viewPoint: CGPoint?, animated: Bool) {
        guard let viewport = platformViewport(), viewport.isUsable, zoom.isFinite, zoom > 0 else { return }
        let scrollView = ios.scrollView
        ios.keyScrollTarget = nil
        let insets = scrollView.obscured
        let point = viewPoint ?? CGPoint(x: insets.left + (bounds.width - insets.left - insets.right) / 2,
                                         y: insets.top + (bounds.height - insets.top - insets.bottom) / 2)
        let local = scrollView.convert(point, from: self)
        let inView = CGPoint(x: local.x - scrollView.contentOffset.x, y: local.y - scrollView.contentOffset.y)
        let document = CGPoint(x: local.x / scrollView.zoomScale, y: local.y / scrollView.zoomScale)
        let apply = {
            scrollView.setZoom(zoom)
            scrollView.contentOffset = scrollView.clampedOffset(
                CGPoint(x: document.x * zoom - inView.x, y: document.y * zoom - inView.y))
        }
        guard animated, window != nil else {
            withoutScrollCallbacks(apply)
            noteScrolled()
            return
        }
        let before = viewport.visible
        ios.zoomAnimations += 1
        ios.selectionView?.isHidden = true
        UIView.animate(withDuration: 0.3, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState]) {
            self.withoutScrollCallbacks(apply)
            // Pages for the whole way, not just the end: none goes blank mid-zoom.
            if let after = self.platformViewport()?.visible {
                self.arrangePages(visible: before.union(after))
            }
        } completion: { _ in
            self.ios.zoomAnimations -= 1
            self.noteScrolled()
            self.placeSelectionView()
        }
        didStartZoomAnimation(from: before, zoom: viewport.zoom, to: zoom)
    }

    /// `layout` (or `layoutMode`) changed: resize the content and lay out again.
    func platformLayoutChanged() {
        // Another layout or document: the selection's text is gone.
        clearSelection()
        takeKeyboardIfFree()
        setNeedsLayout()
    }

    var platformSelectedText: String? {
        ios.selectionView?.selectedText
    }

    func platformClearSelection() {
        ios.selectionView?.clearSelection()
    }

    /// The loaded text or the pages on screen changed.
    func platformAccessibilityChanged() {
        ios.selectionView?.refreshPageLayers()
        accessibilityContentsChanged()
    }

    var platformBackingScale: CGFloat {
        traitCollection.displayScale > 0 ? traitCollection.displayScale : 3
    }

    var platformIsAnimatingZoom: Bool {
        ios.zoomAnimations > 0
    }

    var platformIsPinching: Bool {
        ios.scrollView.isZooming || ios.scrollView.isZoomBouncing
    }

    /// The layer `arrangePages` puts page layers in (the zoomed content).
    var platformContainerLayer: CALayer? {
        ios.scrollView.contentView.layer
    }
}

// MARK: - Layout

extension DocumentView {
    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        ios.isLayingOut = true
        defer { ios.isLayingOut = false }
        let sizeChanged = ios.lastBoundsSize != .zero && ios.lastBoundsSize != bounds.size
        // Read before the new size moves anything: the reading spot to keep.
        let keep = sizeChanged ? ios.settledDestination : nil
        ios.lastBoundsSize = bounds.size
        if window != nil { ios.lastSafeInsets = safeAreaInsets }
        layoutScrolling(safe: ios.lastSafeInsets)
        if let keep { go(to: keep, addsToHistory: false) }
        didLayout()
        ios.settledDestination = readingDestination
        placeSelectionView()
    }

    /// Keeps the pages in the middle across, where dragging moves them otherwise.
    var isCentreLocked: Bool {
        get { ios.scrollView.centresAcross }
        set {
            let scrollView = ios.scrollView
            guard newValue != scrollView.centresAcross else { return }
            scrollView.centresAcross = newValue
            withoutScrollCallbacks { scrollView.updateInsets() }
            if newValue { scrollView.setContentOffset(scrollView.clampedOffset(scrollView.contentOffset), animated: true) }
        }
    }

    /// Whether the pages were dragged clearly away from the middle.
    var isOffCentre: Bool {
        guard !isCentreLocked, let viewport = platformViewport(), viewport.isUsable else { return false }
        let centred = layout.column(viewport.clamped(viewport.origin, centred: true)).x
        return abs(centred - viewport.column.origin.x) * viewport.zoom > 24
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        setNeedsLayout()
    }

    private func layoutScrolling(safe: UIEdgeInsets) {
        let scrollView = ios.scrollView
        withoutScrollCallbacks {
            if scrollView.frame != bounds { scrollView.frame = bounds }
            scrollView.isHorizontal = layout.mode == .horizontal
            scrollView.obscured = UIEdgeInsets(top: safe.top, left: safe.left,
                                               bottom: safe.bottom + bottomObscuredHeight, right: safe.right)
            scrollView.setDocumentSize(layout.size)
            if let fit = platformViewport()?.fit {
                scrollView.setZoomLimits(Self.zoomRange(fit: fit))
            }
            scrollView.updateInsets()
        }
        // Past the end once the room at the bottom is gone: settle back
        // rather than jump on the next touch.
        let clamped = scrollView.clampedOffset(scrollView.contentOffset)
        if hasLaidOutOnce, clamped != scrollView.contentOffset, !scrollView.isTracking, !scrollView.isDecelerating,
           !scrollView.isZooming {
            scrollView.setContentOffset(clamped, animated: true)
        }
    }

    /// Whether the scroll view has been given a document size yet.
    private var hasLaidOutOnce: Bool {
        ios.scrollView.contentSize != .zero
    }

    func withoutScrollCallbacks(_ changes: () -> Void) {
        ios.callbackSuppression += 1
        changes()
        ios.callbackSuppression -= 1
    }

    /// After our own scroll or zoom: pages, current page, prefetch, and the
    /// spot to keep across size changes.
    func noteScrolled() {
        guard !ios.isLayingOut else { return }
        didScroll()
        ios.settledDestination = readingDestination
        placeSelectionView()
    }

    /// Puts the selection over the scroll view's zoomed content, its frame
    /// the content's. Hidden while a zoom is under way: its rectangles are
    /// the old zoom's until the zoom ends and the system asks again.
    func placeSelectionView() {
        guard let selection = ios.selectionView else { return }
        let host = ios.scrollView
        if selection.superview !== host {
            selection.clearSelection()
            host.addSubview(selection)
        }
        selection.content = host.contentView
        selection.matchPageColors()
        if host.isZooming || host.isZoomBouncing || ios.zoomAnimations > 0 {
            selection.isHidden = true
            if host.isZoomBouncing, !host.isZooming, ios.zoomAnimations == 0 {
                // Bouncing back into the zoom range after the pinch ended:
                // nothing else calls when it stops.
                Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(100))
                    self?.placeSelectionView()
                }
            }
            return
        }
        let frame = host.contentView.frame
        let moved = selection.frame != frame
        if moved { selection.frame = frame }
        if moved || selection.isHidden {
            selection.isHidden = false
            selection.selectionGeometryChanged()
        }
    }

    private var scrollCallbacksAreOurs: Bool {
        ios.callbackSuppression > 0 || ios.isLayingOut || ios.zoomAnimations > 0
    }
}

// MARK: - Scroll view delegate

extension DocumentView: UIScrollViewDelegate {
    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        (scrollView as? ZoomingScrollView)?.contentView
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !scrollCallbacksAreOurs else { return }
        // Not ours, so the reader's: a drag, the keyboard, a tap on the status bar.
        userDidInteract()
        noteScrolled()
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        withoutScrollCallbacks { ios.scrollView.updateInsets() }
        guard !scrollCallbacksAreOurs else { return }
        noteScrolled()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        ios.keyScrollTarget = nil
        userDidInteract()
    }

    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
        userDidInteract()
        ios.selectionView?.isHidden = true
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        defer { placeSelectionView() }
        guard ios.callbackSuppression == 0, ios.zoomAnimations == 0 else { return }
        didEndZooming()
        ios.settledDestination = readingDestination
    }

    func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        userDidInteract()
        scrollToStart()
        return false
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        ios.keyScrollTarget = nil
    }
}

// MARK: - Taps

extension DocumentView: UIGestureRecognizerDelegate {
    @objc private func handleSingleTap(_ gesture: UITapGestureRecognizer) {
        handleTap(at: gesture.location(in: self))
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        userDidInteract()
        toggleZoom(at: gesture.location(in: self))
    }

    /// A single tap: clears a selection, or follows a link, or else is a tap
    /// on the page (the reader toggles its bars).
    func handleTap(at point: CGPoint) {
        if selectedText != nil {
            clearSelection()
        } else if let link = link(at: point) {
            follow(link)
        } else {
            onBackgroundTap?()
        }
    }

    func gestureRecognizer(_ gesture: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }

    /// A tap on the selection is the selection's (its menu), not ours.
    override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        if gesture === ios.singleTap, let selection = ios.selectionView,
           selection.selectionContains(gesture.location(in: selection)) {
            return false
        }
        return super.gestureRecognizerShouldBegin(gesture)
    }
}

// MARK: - Keys

extension DocumentView {
    /// In every layout: a hardware keyboard's shortcuts (the reader's ⌘F
    /// and the menu bar's) go up the responder chain from the first
    /// responder, so with none in the reader they go nowhere. Holding it
    /// keeps the keys from the scroll view's own keyboard scrolling, so the
    /// view scrolls for them itself.
    override var canBecomeFirstResponder: Bool { true }

    override var keyCommands: [UIKeyCommand]? {
        let keys: [(String, UIKeyModifierFlags, Selector)] = [
            (UIKeyCommand.inputUpArrow, [], #selector(scrollUp)),
            (UIKeyCommand.inputDownArrow, [], #selector(scrollDown)),
            (UIKeyCommand.inputLeftArrow, [], #selector(scrollLeft)),
            (UIKeyCommand.inputRightArrow, [], #selector(scrollRight)),
            (UIKeyCommand.inputPageUp, [], #selector(stepBack)),
            (UIKeyCommand.inputPageDown, [], #selector(stepForward)),
            (" ", .shift, #selector(stepBack)),
            (" ", [], #selector(stepForward)),
            (UIKeyCommand.inputHome, [], #selector(scrollToStart)),
            (UIKeyCommand.inputEnd, [], #selector(scrollToEnd)),
            (UIKeyCommand.inputUpArrow, .command, #selector(scrollToStart)),
            (UIKeyCommand.inputDownArrow, .command, #selector(scrollToEnd)),
        ]
        return keys.map { input, modifiers, action in
            let command = UIKeyCommand(input: input, modifierFlags: modifiers, action: action)
            command.wantsPriorityOverSystemBehavior = true
            return command
        }
    }

    /// How far an arrow key scrolls, in screen points.
    static let keyboardLineStep: CGFloat = 50

    /// Page Up/Down and space: a screenful.
    @objc private func stepBack() {
        userDidInteract()
        step(forward: false)
    }

    @objc private func stepForward() {
        userDidInteract()
        step(forward: true)
    }

    @objc private func scrollUp() { scrollByKey(dx: 0, dy: -Self.keyboardLineStep) }
    @objc private func scrollDown() { scrollByKey(dx: 0, dy: Self.keyboardLineStep) }
    @objc private func scrollLeft() { scrollByKey(dx: -Self.keyboardLineStep, dy: 0) }
    @objc private func scrollRight() { scrollByKey(dx: Self.keyboardLineStep, dy: 0) }
    @objc private func scrollToStart() {
        guard let viewport = platformViewport(), viewport.isUsable else { return }
        scrollByKey(to: CGPoint(x: viewport.start.x * viewport.zoom, y: viewport.start.y * viewport.zoom))
    }
    @objc private func scrollToEnd() {
        guard let viewport = platformViewport(), viewport.isUsable else { return }
        scrollByKey(to: CGPoint(x: viewport.end.x * viewport.zoom, y: viewport.end.y * viewport.zoom))
    }

    /// Scrolls by a key, on from where the scroll an earlier key started is
    /// heading, so quick presses add up. In the horizontal layout, an up or
    /// down step goes along the row when the row fits the view's height.
    private func scrollByKey(dx: CGFloat, dy: CGFloat) {
        let scrollView = ios.scrollView
        let base = ios.keyScrollTarget ?? scrollView.contentOffset
        var step = CGPoint(x: dx, y: dy)
        if layoutMode == .horizontal, dx == 0, let viewport = platformViewport(), viewport.isUsable,
           viewport.layout.size.height * viewport.zoom
               <= viewport.size.height - viewport.insets.top - viewport.insets.bottom + 0.5 {
            step = CGPoint(x: dy, y: 0)
        }
        scrollByKey(to: CGPoint(x: base.x + step.x, y: base.y + step.y))
    }

    private func scrollByKey(to offset: CGPoint) {
        let scrollView = ios.scrollView
        let target = scrollView.clampedOffset(offset)
        guard target != scrollView.contentOffset else { return }
        userDidInteract()
        scrollView.setContentOffset(target, animated: true)
        ios.keyScrollTarget = target
    }

    /// Takes the keyboard, from a text field too.
    func takeKeyboard() {
        guard window != nil else { return }
        becomeFirstResponder()
    }

    /// Takes the keyboard unless something in the window is taking typing
    /// (the search field, the text selection, an alert's field) or something
    /// presented over the reader (a sheet) has it. Anything else may have
    /// it, like the document browser the reader replaces. While an alert or
    /// a sheet comes or goes, the system hands the keyboard over itself
    /// (back to this view, if it had it): it looks again once that is done.
    func takeKeyboardIfFree() {
        guard let window, !isFirstResponder else { return }
        var top = window.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        if let transition = top?.transitionCoordinator, transition.animate(alongsideTransition: nil, completion: {
            [weak self] _ in DispatchQueue.main.async { self?.takeKeyboardIfFree() }
        }) {
            return
        }
        if let current = UIResponder.keyWindowFirstResponder as? UIView, current.window === window {
            if current is UIKeyInput { return }
            if let cover = top?.view, current.isDescendant(of: cover), !isDescendant(of: cover) { return }
        }
        takeKeyboard()
    }
}

private extension UIResponder {
    /// The key window's first responder, if it has one: a nil-targeted
    /// action goes to it first.
    static var keyWindowFirstResponder: UIResponder? {
        found = nil
        UIApplication.shared.sendAction(#selector(reportFirstResponder), to: nil, from: nil, for: nil)
        return found
    }

    private static weak var found: UIResponder?

    @objc(nightPdfReportFirstResponder) private func reportFirstResponder() {
        UIResponder.found = self
    }
}

// MARK: - Window

extension DocumentView {
    // Touches anywhere in the window, including the SwiftUI bars and sheets.
    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        window?.removeGestureRecognizer(ios.touchObserver)
        ios.touchObserver.touchChanged = { [weak self] isDown in self?.onTouch?(isDown) }
        newWindow?.addGestureRecognizer(ios.touchObserver)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        ios.windowObservers.forEach(NotificationCenter.default.removeObserver)
        ios.windowObservers = []
        if window == nil { ios.sidebarTouches.removeFromSuperview() }
        takeKeyboardIfFree()
        guard let scene = window?.windowScene else { return }
        onSceneActivity?(scene.activationState == .foregroundActive)
        for (name, isActive) in [(UIScene.didActivateNotification, true), (UIScene.willDeactivateNotification, false)] {
            ios.windowObservers.append(NotificationCenter.default.addObserver(forName: name, object: scene, queue: .main) {
                [weak self] _ in MainActor.assumeIsolated {
                    self?.onSceneActivity?(isActive)
                    if isActive { self?.takeKeyboardIfFree() }
                }
            })
        }
        // A text field let the keyboard go (Return, Done, a tap on the page):
        // take it back once whatever takes over has.
        for name in [UITextField.textDidEndEditingNotification, UITextView.textDidEndEditingNotification] {
            ios.windowObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
                [weak self] note in
                let field = note.object as? UIView
                MainActor.assumeIsolated {
                    guard let self, let field, field.window === self.window else { return }
                    DispatchQueue.main.async { self.takeKeyboardIfFree() }
                }
            })
        }
    }
}

// MARK: - Zooming scroll view

/// A scroll view zooming one content view whose bounds are a layout's size
/// in document points, so the zoom is screen points per document point.
/// Content may be moved across until only a strip of it is left in the
/// unobscured area (up and down, in the horizontal layout).
class ZoomingScrollView: UIScrollView {
    let contentView = UIView()
    /// What the safe area and the bars cover along each edge.
    var obscured: UIEdgeInsets = .zero
    var isHorizontal = false
    var centresAcross = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentInsetAdjustmentBehavior = .never
        automaticallyAdjustsScrollIndicatorInsets = false
        bouncesZoom = true
        decelerationRate = .normal
        backgroundColor = .clear
        addSubview(contentView)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Gives the content a new size in document points, keeping the zoom.
    func setDocumentSize(_ size: CGSize) {
        guard contentView.bounds.size != size else { return }
        let zoom = zoomScale
        minimumZoomScale = min(minimumZoomScale, 1)
        maximumZoomScale = max(maximumZoomScale, 1)
        zoomScale = 1
        contentView.frame = CGRect(origin: .zero, size: size)
        contentSize = size
        setZoom(zoom)
    }

    /// The pinch range; widened to the current zoom until the next change
    /// brings it in, so setting the limits never jumps.
    func setZoomLimits(_ range: ClosedRange<CGFloat>) {
        minimumZoomScale = min(range.lowerBound, zoomScale)
        maximumZoomScale = max(range.upperBound, zoomScale)
    }

    func setZoom(_ zoom: CGFloat) {
        guard zoom.isFinite, zoom > 0 else { return }
        if zoom < minimumZoomScale { minimumZoomScale = zoom }
        if zoom > maximumZoomScale { maximumZoomScale = zoom }
        if zoomScale != zoom { zoomScale = zoom }
        updateInsets()
    }

    /// The obscured edges plus room to move the content from side to side
    /// until only a strip of it is left (up and down, in the horizontal
    /// layout).
    func updateInsets() {
        let content = contentView.frame.size
        let area = isHorizontal ? bounds.height - obscured.top - obscured.bottom
                                : bounds.width - obscured.left - obscured.right
        let across = isHorizontal ? content.height : content.width
        let room = centresAcross ? max(area - across, 0) / 2 : area - min(Viewport.dragStrip, across, area)
        let dx = isHorizontal ? 0 : room
        let dy = isHorizontal ? room : 0
        let inset = UIEdgeInsets(top: obscured.top + dy, left: obscured.left + dx,
                                 bottom: obscured.bottom + dy, right: obscured.right + dx)
        if contentInset != inset { contentInset = inset }
        let indicators = UIEdgeInsets(top: obscured.top, left: 0, bottom: obscured.bottom, right: 0)
        if verticalScrollIndicatorInsets != indicators { verticalScrollIndicatorInsets = indicators }
        let along = isHorizontal ? UIEdgeInsets(top: 0, left: obscured.left, bottom: obscured.bottom, right: obscured.right)
                                 : .zero
        if horizontalScrollIndicatorInsets != along { horizontalScrollIndicatorInsets = along }
    }

    /// An offset moved into the scroll range.
    func clampedOffset(_ offset: CGPoint) -> CGPoint {
        let inset = contentInset
        let minX = -inset.left, maxX = max(minX, contentSize.width - bounds.width + inset.right)
        let minY = -inset.top, maxY = max(minY, contentSize.height - bounds.height + inset.bottom)
        return CGPoint(x: min(max(offset.x, minX), maxX), y: min(max(offset.y, minY), maxY))
    }

    override func scrollRectToVisible(_ rect: CGRect, animated: Bool) {
        guard !bounds.inset(by: obscured).contains(rect) else { return }
        super.scrollRectToVisible(rect, animated: animated)
    }
}

// MARK: - Touches

/// Lies over the part of the navigation bar the sidebar shows through, and
/// hands its touches on to the reader: the bar would keep them.
final class SidebarTouches: UIView {
    weak var reader: UIView?

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard bounds.contains(point), let reader else { return nil }
        return reader.hitTest(convert(point, to: reader), with: event)
    }
}

/// Reports touches without taking part in gesture handling.
final class TouchObserver: UIGestureRecognizer {
    var touchChanged: ((Bool) -> Void)?

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesEnded = false
    }

    override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        touchChanged?(true)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        finishIfLifted(event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        finishIfLifted(event)
    }

    private func finishIfLifted(_ event: UIEvent) {
        let lifted = event.allTouches?.allSatisfy { $0.phase == .ended || $0.phase == .cancelled } ?? true
        guard lifted else { return }
        touchChanged?(false)
        state = .failed   // resets to .possible for the next touch
    }
}
#endif
