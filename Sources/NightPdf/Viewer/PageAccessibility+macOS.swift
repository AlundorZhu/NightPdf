//
//  PageAccessibility+macOS.swift
//  NightPdf
//

#if os(macOS)
import AppKit
internal import NightPdfCore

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
    let link: Link?

    init(view: DocumentView, page: Int, link: Link?) {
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
            view?.document?.core.textIfLoaded(page: page)?.string()
        }
    }

    override func accessibilityLabel() -> String? {
        guard let link else { return "Page \(page + 1)" }
        let view = view, page = page
        return MainActor.assumeIsolated {
            view?.document?.core.linkLabel(link: link, page: page)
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
        let pages = platformViewport()?.nearbyPages() ?? []
        guard let document, !pages.isEmpty else {
            mac.accessibilityElements = []
            mac.accessibilityKey = nil
            return
        }
        let loaded = Set(pages.filter { document.core.textIfLoaded(page: $0) != nil })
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
                for (index, link) in document.core.links(page: page).enumerated() {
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

    /// Where a page (or a link on it) is on screen, now.
    func screenFrame(page: Int, link: Link?) -> NSRect {
        guard let window, let document, document.pages.indices.contains(page),
              let rect = platformViewport()?.documentRect(user: link?.rect ?? document.pages[page].crop, page: page)
        else { return .zero }
        return window.convertToScreen(mac.contentView.convert(rect, to: nil))
    }
}
#endif
