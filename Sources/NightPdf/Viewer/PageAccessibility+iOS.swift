//
//  PageAccessibility+iOS.swift
//  NightPdf
//

#if os(iOS)
import UIKit
internal import NightPdfCore

/// VoiceOver's view of the document: one element per page on screen (and
/// one either side), carrying the page's text, and one per link on those
/// pages. Nothing walks the whole document. Frames are worked out on every
/// query from where the page is now, so they stay right through scrolling
/// and zooming; the list itself changes only with the pages it covers.
final class PageAccessibility {
    var pages: [Int] = []
    var document: ObjectIdentifier?
    var elements: [UIAccessibilityElement] = []
    var notice: Task<Void, Never>?
}

/// A page: "Page N", its text as the value.
final class PageAccessibilityElement: UIAccessibilityElement {
    let page: Int

    init(view: DocumentView, page: Int) {
        self.page = page
        super.init(accessibilityContainer: view)
        accessibilityIdentifier = "page.\(page + 1)"
        accessibilityLabel = "Page \(page + 1)"
    }

    private var view: DocumentView? { accessibilityContainer as? DocumentView }

    override var accessibilityValue: String? {
        get { view?.document?.core.textIfLoaded(page: page)?.string() }
        set {}
    }

    override var accessibilityFrame: CGRect {
        get { view?.accessibilityScreenFrame(page: page) ?? .zero }
        set {}
    }
}

/// A link: the text under it, or where it goes.
final class LinkAccessibilityElement: UIAccessibilityElement {
    let page: Int
    let link: Link

    init(view: DocumentView, page: Int, index: Int, link: Link) {
        self.page = page
        self.link = link
        super.init(accessibilityContainer: view)
        accessibilityIdentifier = "link.\(page + 1).\(index + 1)"
        accessibilityTraits = .link
    }

    private var view: DocumentView? { accessibilityContainer as? DocumentView }

    override var accessibilityLabel: String? {
        get { view?.document?.core.linkLabel(link: link, page: page) }
        set {}
    }

    override var accessibilityFrame: CGRect {
        get {
            view?.accessibilityScreenFrame(page: page, userRect: link.rect) ?? .zero
        }
        set {}
    }

    override func accessibilityActivate() -> Bool {
        view?.follow(link)
        return true
    }
}

extension DocumentView {
    override var accessibilityElements: [Any]? {
        get { currentAccessibilityElements() }
        set {}
    }

    /// Screenfuls for VoiceOver's three-finger swipes (sideways ones in the
    /// horizontal layout).
    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        let (ahead, back): (UIAccessibilityScrollDirection, UIAccessibilityScrollDirection) =
            layoutMode == .horizontal ? (.right, .left) : (.down, .up)
        let forward: Bool
        switch direction {
        case ahead, .next: forward = true
        case back, .previous: forward = false
        default: return false
        }
        guard let document, document.pageCount > 0 else { return false }
        userDidInteract()
        if let viewport = platformViewport() {
            platformScroll(to: viewport.originStepping(forward: forward, overlap: nil), animated: false)
        }
        UIAccessibility.post(notification: .pageScrolled,
                             argument: "Page \(currentPageIndex + 1) of \(document.pageCount)")
        return true
    }

    /// The loaded text or the pages on screen changed: VoiceOver looks again
    /// (once things settle).
    func accessibilityContentsChanged() {
        guard UIAccessibility.isVoiceOverRunning else { return }
        ios.accessibility.notice?.cancel()
        ios.accessibility.notice = Task {
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            UIAccessibility.post(notification: .layoutChanged, argument: nil)
        }
    }

    /// Where a page, or a rectangle on it in user space, is on screen now.
    func accessibilityScreenFrame(page: Int, userRect: CGRect? = nil) -> CGRect {
        guard let document, document.pages.indices.contains(page), let viewport = platformViewport(),
              let rect = viewport.documentRect(user: userRect ?? document.pages[page].crop, page: page) else { return .zero }
        return UIAccessibility.convertToScreenCoordinates(ios.scrollView.contentView.convert(rect, to: self), in: self)
    }

    private func currentAccessibilityElements() -> [Any] {
        let pages = platformViewport()?.nearbyPages() ?? []
        let documentID = document.map(ObjectIdentifier.init)
        let state = ios.accessibility
        if pages != state.pages || documentID != state.document {
            state.pages = pages
            state.document = documentID
            state.elements = pages.flatMap { page -> [UIAccessibilityElement] in
                let links = document?.core.links(page: page) ?? []
                return [PageAccessibilityElement(view: self, page: page)]
                    + links.enumerated().map { LinkAccessibilityElement(view: self, page: page, index: $0, link: $1) }
            }
        }
        return state.elements
    }
}
#endif
