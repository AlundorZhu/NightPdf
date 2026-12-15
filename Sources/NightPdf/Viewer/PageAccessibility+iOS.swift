//
//  PageAccessibility+iOS.swift
//  NightPdf
//

#if os(iOS)
import UIKit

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
        get { view?.document?.textIfLoaded(onPage: page)?.string as String? }
        set {}
    }

    override var accessibilityFrame: CGRect {
        get { view?.accessibilityScreenFrame(page: page, displayRect: nil) ?? .zero }
        set {}
    }
}

/// A link: the text under it, or where it goes.
final class LinkAccessibilityElement: UIAccessibilityElement {
    let page: Int
    let link: PageLink

    init(view: DocumentView, page: Int, index: Int, link: PageLink) {
        self.page = page
        self.link = link
        super.init(accessibilityContainer: view)
        accessibilityIdentifier = "link.\(page + 1).\(index + 1)"
        accessibilityTraits = .link
    }

    private var view: DocumentView? { accessibilityContainer as? DocumentView }

    override var accessibilityLabel: String? {
        get { view?.accessibilityLabel(for: link, onPage: page) }
        set {}
    }

    override var accessibilityFrame: CGRect {
        get {
            guard let view, let geometry = view.document?.pages[page] else { return .zero }
            return view.accessibilityScreenFrame(page: page, displayRect: link.rect.applying(geometry.toDisplay))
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

    /// Page turns and screenfuls for VoiceOver's three-finger swipes.
    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        let forward: Bool
        switch direction {
        case .down, .next: forward = true
        case .up, .previous: forward = false
        default: return false
        }
        guard let document, document.pageCount > 0 else { return false }
        userDidInteract()
        if layoutMode == .paged {
            let page = min(max(currentPageIndex + (forward ? 1 : -1), 0), document.pageCount - 1)
            platformShowPage(page, animated: false)
        } else if let viewport = platformViewport(), viewport.isUsable {
            platformScroll(to: viewport.origin(stepping: forward), animated: false)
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

    /// A page rectangle in display points (nil: the whole page), on screen.
    func accessibilityScreenFrame(page: Int, displayRect: CGRect?) -> CGRect {
        guard let document, document.pages.indices.contains(page) else { return .zero }
        let rect = displayRect ?? CGRect(origin: .zero, size: document.pages[page].size)
        let local: CGRect
        if let pageLayer = livePageLayers[page], pageLayer.superlayer != nil {
            local = pageLayer.convert(rect, to: layer)
        } else if layoutMode != .paged, layoutPages.contains(page), let viewport = platformViewport(),
                  viewport.isUsable {
            let frame = layout.frames[page - layoutPages.lowerBound]
            local = CGRect(x: (frame.minX + rect.minX - viewport.origin.x) * viewport.zoom,
                           y: (frame.minY + rect.minY - viewport.origin.y) * viewport.zoom,
                           width: rect.width * viewport.zoom, height: rect.height * viewport.zoom)
        } else {
            return .zero
        }
        return UIAccessibility.convertToScreenCoordinates(local, in: self)
    }

    /// The text under a link, or else its web host or target page.
    func accessibilityLabel(for link: PageLink, onPage page: Int) -> String {
        if let text = document?.textIfLoaded(onPage: page), let range = text.range(under: link) {
            let words = text.string.substring(with: range).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if !words.isEmpty { return words }
        }
        switch link.action {
        case .url(let url): return url.host() ?? url.absoluteString
        case .goTo(let destination): return "Page \(destination.pageIndex + 1)"
        case .named(.next): return "Next Page"
        case .named(.previous): return "Previous Page"
        case .named(.first): return "First Page"
        case .named(.last): return "Last Page"
        case .unsupported: return "Link"
        }
    }

    private func currentAccessibilityElements() -> [Any] {
        let pages = accessibilityPages()
        let documentID = document.map(ObjectIdentifier.init)
        let state = ios.accessibility
        if pages != state.pages || documentID != state.document {
            state.pages = pages
            state.document = documentID
            state.elements = pages.flatMap { page -> [UIAccessibilityElement] in
                let links = document?.links(onPage: page) ?? []
                return [PageAccessibilityElement(view: self, page: page)]
                    + links.enumerated().map { LinkAccessibilityElement(view: self, page: page, index: $0, link: $1) }
            }
        }
        return state.elements
    }

    /// The pages on screen and one either side (paged: the page shown).
    private func accessibilityPages() -> [Int] {
        guard let document, document.pageCount > 0, let viewport = platformViewport(), viewport.isUsable else {
            return []
        }
        if layoutMode == .paged { return [currentPageIndex] }
        let shown = layout.rows(intersecting: viewport.visible).flatMap { Array(layout.rows[$0].pages) }
            .map { $0 + layoutPages.lowerBound }
        guard let first = shown.min(), let last = shown.max() else { return [] }
        return Array(max(first - 1, 0)...min(last + 1, document.pageCount - 1))
    }
}
#endif
