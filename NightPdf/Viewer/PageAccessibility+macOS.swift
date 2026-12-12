//
//  PageAccessibility+macOS.swift
//  NightPdf
//

#if os(macOS)
import AppKit

/// A page, or a link on one, for VoiceOver (and the tests): pages read their
/// text, links say where they go and follow on press. Only the pages on
/// screen and one either side have elements; nothing walks the document.
///
/// The frame is worked out on every query from the page's place in the
/// layout, so it stays right as the reader scrolls and zooms.
final class PageAccessibilityElement: NSAccessibilityElement {
    weak var view: DocumentView?
    let page: Int
    let link: PageLink?

    init(view: DocumentView, page: Int, link: PageLink?) {
        self.view = view
        self.page = page
        self.link = link
        super.init()
    }

    override func accessibilityFrame() -> NSRect {
        view?.screenFrame(page: page, link: link) ?? .zero
    }

    override func accessibilityParent() -> Any? {
        view?.mac.contentView
    }

    override func accessibilityPerformPress() -> Bool {
        guard let link, let view else { return false }
        view.follow(link)
        return true
    }
}

extension DocumentContentView {
    override func accessibilityChildren() -> [Any]? {
        owner?.mac.accessibilityElements
    }
}

extension DocumentView {
    /// Once, as the view is built: the pages' container is the document.
    func installAccessibility() {
        let content = mac.contentView
        content.setAccessibilityElement(true)
        content.setAccessibilityRole(.group)
        content.setAccessibilityLabel("Document")
        content.setAccessibilityIdentifier("document")
    }

    /// Elements for the pages on screen ± 1 and their links, after the pages
    /// on screen or their loaded text changed. VoiceOver hears about it
    /// (once things settle) only while it runs.
    func rebuildAccessibilityElements() {
        guard let document, let viewport = platformViewport(), viewport.isUsable else {
            mac.accessibilityElements = []
            return
        }
        let shown = layout.rows(intersecting: viewport.visible).flatMap { Array(layout.rows[$0].pages) }
            .map { $0 + layoutPages.lowerBound }
        guard let first = shown.min(), let last = shown.max() else {
            mac.accessibilityElements = []
            return
        }
        // Neighbours only where the layout has them (not in the paged layout).
        let pages = max(first - 1, layoutPages.lowerBound)...min(last + 1, layoutPages.upperBound - 1)
        var elements: [PageAccessibilityElement] = []
        for page in pages {
            let text = document.textIfLoaded(onPage: page)
            let element = PageAccessibilityElement(view: self, page: page, link: nil)
            element.setAccessibilityRole(.group)
            element.setAccessibilityLabel("Page \(page + 1)")
            element.setAccessibilityIdentifier("page.\(page + 1)")
            if let text { element.setAccessibilityValue(text.string as String) }
            elements.append(element)
            for (index, link) in document.links(onPage: page).enumerated() {
                let element = PageAccessibilityElement(view: self, page: page, link: link)
                element.setAccessibilityRole(.link)
                element.setAccessibilityLabel(Self.label(of: link, text: text))
                element.setAccessibilityIdentifier("link.\(page + 1).\(index + 1)")
                elements.append(element)
            }
        }
        mac.accessibilityElements = elements

        guard NSWorkspace.shared.isVoiceOverEnabled else { return }
        mac.accessibilityNotice?.cancel()
        mac.accessibilityNotice = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, let self else { return }
            NSAccessibility.post(element: self.mac.contentView, notification: .layoutChanged)
        }
    }

    /// The text under a link; else its web address's host or the page it
    /// goes to.
    static func label(of link: PageLink, text: PageText?) -> String {
        if let text {
            var start = Int.max, end = 0
            for item in text.items where !item.isNewline {
                let quad = item.quad
                let centre = CGPoint(x: (quad.p0.x + quad.p2.x) / 2, y: (quad.p0.y + quad.p2.y) / 2)
                if link.contains(centre) {
                    start = min(start, item.range.location)
                    end = max(end, NSMaxRange(item.range))
                }
            }
            if start < end {
                let words = text.string.substring(with: NSRange(location: start, length: end - start))
                    .split(whereSeparator: \.isWhitespace).joined(separator: " ")
                if !words.isEmpty { return words }
            }
        }
        switch link.action {
        case .url(let url):
            return url.host() ?? url.absoluteString
        case .goTo(let destination):
            return "Page \(destination.pageIndex + 1)"
        case .named(let action):
            switch action {
            case .next: return "Next Page"
            case .previous: return "Previous Page"
            case .first: return "First Page"
            case .last: return "Last Page"
            }
        case .unsupported:
            return "Link"
        }
    }

    /// Where a page (or a link on it) is on screen, now.
    func screenFrame(page: Int, link: PageLink?) -> NSRect {
        guard let window, let document, layoutPages.contains(page), document.pages.indices.contains(page) else {
            return .zero
        }
        let frame = layout.frames[page - layoutPages.lowerBound]
        var rect = frame
        if let link {
            rect = link.rect.applying(document.pages[page].toDisplay).offsetBy(dx: frame.minX, dy: frame.minY)
        }
        guard rect.minX.isFinite, rect.minY.isFinite, rect.width.isFinite, rect.height.isFinite else { return .zero }
        return window.convertToScreen(mac.contentView.convert(rect, to: nil))
    }
}
#endif
