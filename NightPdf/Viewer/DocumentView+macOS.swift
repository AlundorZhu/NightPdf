//
//  DocumentView+macOS.swift
//  NightPdf
//

#if os(macOS)
import AppKit

/// The Mac document view's stored state (extensions can't add stored
/// properties to `DocumentView`).
final class MacState {
    /// A content area waiting for the end of a live resize to become the
    /// render base (`DocumentView.commitRenderBase()`).
    var pendingRenderArea: CGSize?
}

// The hooks DocumentView.swift calls. Placeholders until the scroll view
// implementation lands: no viewport, so jumps and restores wait.
extension DocumentView {
    /// Once, from `init(frame:)`: builds the view hierarchy.
    func platformInstall() {
        wantsLayer = true
    }

    /// What is on screen: the whole document in scrolling layouts, the
    /// current page (`layout` is that page alone) in the paged one. nil while
    /// the view can't scroll (no size, no document, mid-layout). Must not need
    /// a window.
    func platformViewport() -> Viewport? {
        nil
    }

    /// Scrolls so `origin` (a document point of `layout`) is at the top-left.
    func platformScroll(to origin: CGPoint, animated: Bool) {
    }

    /// Sets the magnification, keeping `viewPoint` (or the middle) in place.
    func platformSetZoom(_ zoom: CGFloat, centeredAt viewPoint: CGPoint?, animated: Bool) {
    }

    /// `layout` (or `layoutMode`) changed: resize the content and lay out again.
    func platformLayoutChanged() {
        needsLayout = true
    }

    /// Paged layout: show a page (and call `setPagedLayoutPage` / `setCurrentPage`).
    func platformShowPage(_ page: Int, animated: Bool) {
    }

    var platformSelectedText: String? {
        nil
    }

    func platformClearSelection() {
    }

    /// The loaded text or the pages on screen changed.
    func platformAccessibilityChanged() {
    }

    var platformBackingScale: CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    }

    /// The layer `arrangePages` puts page layers in (the flipped document
    /// view's); nil when there is none yet.
    var platformContainerLayer: CALayer? {
        layer
    }
}
#endif
