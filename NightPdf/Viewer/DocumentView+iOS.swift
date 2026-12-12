//
//  DocumentView+iOS.swift
//  NightPdf
//

#if os(iOS)
import UIKit

/// The iOS document view's stored state (extensions can't add stored
/// properties to `DocumentView`).
final class IOSState {
}

// The hooks DocumentView.swift calls. Placeholders until the scroll view
// implementation lands: no viewport, so jumps and restores wait.
extension DocumentView {
    /// Once, from `init(frame:)`: builds the view hierarchy.
    func platformInstall() {
        backgroundColor = Self.canvasColor
        clipsToBounds = true
    }

    /// What is on screen: the whole document in scrolling layouts, the
    /// current page (`layout` is that page alone) in the paged one. nil while
    /// the view can't scroll (no size, no document). Must not need a window.
    func platformViewport() -> Viewport? {
        nil
    }

    /// Scrolls so `origin` (a document point of `layout`) is at the top-left.
    func platformScroll(to origin: CGPoint, animated: Bool) {
    }

    /// Sets the zoom, keeping `viewPoint` (or the middle of the view) in place.
    func platformSetZoom(_ zoom: CGFloat, centeredAt viewPoint: CGPoint?, animated: Bool) {
    }

    /// `layout` (or `layoutMode`) changed: resize the content and lay out again.
    func platformLayoutChanged() {
        setNeedsLayout()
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
        traitCollection.displayScale > 0 ? traitCollection.displayScale : 3
    }

    /// The layer `arrangePages` puts page layers in (the zoomed content);
    /// nil when the platform places them itself.
    var platformContainerLayer: CALayer? {
        layer
    }

    func platformBottomInsetChanged() {
    }
}
#endif
