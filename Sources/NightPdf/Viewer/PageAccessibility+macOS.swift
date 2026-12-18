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
/// The frame, a page's text and a link's label are worked out on every query
/// (from the page's place in the layout, and the text loaded now), so they
/// stay right as the reader scrolls and zooms and as text loads, and the
/// elements, which VoiceOver's focus is on, can stay.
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
        let view = view, page = page, link = link
        return MainActor.assumeIsolated {
            view?.screenFrame(page: page, link: link) ?? .zero
        }
    }

    override func accessibilityValue() -> Any? {
        guard link == nil else { return nil }
        let view = view, page = page
        return MainActor.assumeIsolated { () -> String? in
            view?.document?.textIfLoaded(onPage: page).map { $0.string as String }
        }
    }

    override func accessibilityLabel() -> String? {
        guard let link else { return "Page \(page + 1)" }
        let view = view, page = page
        return MainActor.assumeIsolated {
            DocumentView.label(of: link, text: view?.document?.textIfLoaded(onPage: page))
        }
    }

    override func accessibilityParent() -> Any? {
        let view = view
        return MainActor.assumeIsolated { () -> NSView? in
            view?.mac.contentView
        }
    }

    override func accessibilityPerformPress() -> Bool {
        guard let link, let view else { return false }
        MainActor.assumeIsolated {
            view.follow(link)
        }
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
    /// on screen or their loaded text changed. They are made again only when
    /// those pages (or the document) change. VoiceOver hears about it (once
    /// things settle) only while it runs.
    func rebuildAccessibilityElements() {
        guard let document, let viewport = platformViewport(), viewport.isUsable else {
            mac.accessibilityElements = []
            mac.accessibilityKey = nil
            return
        }
        let shown = layout.rows(intersecting: viewport.visible).flatMap { Array(layout.rows[$0].pages) }
        guard let first = shown.min(), let last = shown.max() else {
            mac.accessibilityElements = []
            mac.accessibilityKey = nil
            return
        }
        let pages = max(first - 1, 0)...min(last + 1, document.pageCount - 1)
        let loaded = Set(pages.filter { document.textIfLoaded(onPage: $0) != nil })
        if let key = mac.accessibilityKey, key.document === document, key.pages == pages {
            guard key.loaded != loaded else { return }
            mac.accessibilityKey?.loaded = loaded
        } else {
            var elements: [PageAccessibilityElement] = []
            for page in pages {
                let element = PageAccessibilityElement(view: self, page: page, link: nil)
                element.setAccessibilityRole(.group)
                element.setAccessibilityIdentifier("page.\(page + 1)")
                elements.append(element)
                for (index, link) in document.links(onPage: page).enumerated() {
                    let element = PageAccessibilityElement(view: self, page: page, link: link)
                    element.setAccessibilityRole(.link)
                    element.setAccessibilityIdentifier("link.\(page + 1).\(index + 1)")
                    elements.append(element)
                }
            }
            mac.accessibilityElements = elements
            mac.accessibilityKey = AccessibilityKey(document: document, pages: pages, loaded: loaded)
        }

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
        if let text, let range = text.range(under: link) {
            let words = text.string.substring(with: range).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if !words.isEmpty { return words }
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
        guard let window, let document, layout.frames.indices.contains(page), document.pages.indices.contains(page) else {
            return .zero
        }
        let frame = layout.frames[page]
        var rect = frame
        if let link {
            rect = link.rect.applying(document.pages[page].toDisplay).offsetBy(dx: frame.minX, dy: frame.minY)
        }
        guard rect.minX.isFinite, rect.minY.isFinite, rect.width.isFinite, rect.height.isFinite else { return .zero }
        return window.convertToScreen(mac.contentView.convert(rect, to: nil))
    }
}
#endif
