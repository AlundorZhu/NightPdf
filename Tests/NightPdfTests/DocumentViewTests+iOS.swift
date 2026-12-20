//
//  DocumentViewTests+iOS.swift
//  NightPdfTests
//

#if os(iOS)
import Testing
import UIKit
@testable import NightPdf

/// The iOS document view in a real window of the test host: fit, refit on
/// size changes, manual zoom, pending jumps and restores, insets, links and
/// taps, and the tiles' render base.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct DocumentViewTests {
    /// A document view filling a view controller in its own window.
    @MainActor final class Host {
        let window: UIWindow
        let controller = UIViewController()
        let view: DocumentView
        let document: HayroDocument

        init(document: HayroDocument? = nil, mode: PageLayout = .continuous,
             before: (DocumentView) -> Void = { _ in }) throws {
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            window = UIWindow(windowScene: scene)
            window.rootViewController = controller
            self.document = try document ?? HayroDocument(data: TestPDF.fetched("tracemonkey"))
            view = DocumentView(frame: .zero)
            view.document = self.document
            view.layoutMode = mode
            before(view)
            window.isHidden = false
            controller.view.addSubview(view)
            view.frame = controller.view.bounds
            layout()
        }

        func layout() {
            controller.view.layoutIfNeeded()
            view.layoutIfNeeded()
        }

        func resize(_ size: CGSize) {
            view.frame = CGRect(origin: .zero, size: size)
            layout()
        }

        /// The fit for the view's width between the safe area's sides.
        var fit: CGFloat {
            let safe = view.safeAreaInsets
            return (view.bounds.width - safe.left - safe.right) / 612
        }

        /// A user-space point of a page, in the view's coordinates.
        func viewPoint(_ user: CGPoint, page: Int) throws -> CGPoint {
            let viewport = try #require(view.platformViewport())
            let document = viewport.documentPoint(user, page: page)
            return CGPoint(x: (document.x - viewport.origin.x) * viewport.zoom,
                           y: (document.y - viewport.origin.y) * viewport.zoom)
        }

        deinit {
            MainActor.assumeIsolated { window.isHidden = true }
        }
    }

    /// `checksLeft: false` for destinations not read from the view: a jump
    /// keeps x while the page is in view, so only a reading destination's
    /// own left comes back.
    static func expectClose(_ a: PageDestination?, _ b: PageDestination?, within tolerance: CGFloat,
                            checksLeft: Bool = true, sourceLocation: SourceLocation = #_sourceLocation) {
        guard let a, let b else {
            Issue.record("missing destination: \(String(describing: a)) vs \(String(describing: b))",
                         sourceLocation: sourceLocation)
            return
        }
        #expect(a.pageIndex == b.pageIndex, sourceLocation: sourceLocation)
        if checksLeft {
            #expect(abs((a.left ?? .nan) - (b.left ?? .nan)) < tolerance, "\(a) vs \(b)", sourceLocation: sourceLocation)
        }
        #expect(abs((a.top ?? .nan) - (b.top ?? .nan)) < tolerance, "\(a) vs \(b)", sourceLocation: sourceLocation)
    }

    /// Waits on the main actor (layout, animations and drawing go on).
    static func wait(_ seconds: Double) async {
        try? await Task.sleep(for: .seconds(seconds))
    }

    // MARK: - Fit, refit, zoom

    @Test func fitsTheWidthAndShowsThePageTopOnFirstLayout() throws {
        let host = try Host()
        let view = host.view
        #expect(abs(view.zoom - host.fit) < 1e-6)
        #expect(view.autoScales)
        #expect(view.currentPageIndex == 0)
        // The page's top edge on the reading line, unless that would bring the
        // padding above the page's margin down past the top bar (a small zoom:
        // the margin is shorter on screen than the reading margin).
        #expect(view.readingDestination?.pageIndex == 0)
        let scrollView = view.ios.scrollView
        let readingLineOffset = view.layout.frames[0].minY * view.zoom - scrollView.contentInset.top - Viewport.readingMargin
        let start = view.layout.span.lowerBound * view.zoom - scrollView.contentInset.top
        #expect(abs(scrollView.contentOffset.y - max(readingLineOffset, start)) < 0.5,
                "\(scrollView.contentOffset.y) vs \(readingLineOffset), start \(start)")
        #expect(scrollView.minimumZoomScale <= host.fit + 1e-6 && scrollView.maximumZoomScale >= 12 * host.fit - 1e-6)
    }

    @Test func sizeChangeRefitsKeepingTheReadingSpot() throws {
        let host = try Host()
        let view = host.view
        // A scroll of the reader's own (not a jump: no anchor to fall back on)
        // into the second page, whatever the screen's size.
        view.ios.scrollView.contentOffset.y += (view.layout.frames[1].minY + 150) * view.zoom
        let before = try #require(view.readingDestination)
        #expect(before.pageIndex > 0)

        // Like a rotation: new size and a different top inset in one pass.
        let portrait = view.bounds.size
        host.controller.additionalSafeAreaInsets.top = 40
        host.resize(CGSize(width: portrait.height, height: portrait.width))
        #expect(abs(view.zoom - host.fit) < 1e-6, "refitted to the new width")
        Self.expectClose(view.readingDestination, before, within: 1)

        host.controller.additionalSafeAreaInsets.top = 0
        host.resize(portrait)
        #expect(abs(view.zoom - host.fit) < 1e-6)
        Self.expectClose(view.readingDestination, before, within: 1)
    }

    @Test func manualZoomIsKeptAndTheRenderBaseFollowsIt() async throws {
        let host = try Host()
        let view = host.view
        view.zoomIn()
        for _ in 0..<400 where view.platformIsAnimatingZoom { await Self.wait(0.05) }
        view.zoomIn()
        for _ in 0..<400 where view.platformIsAnimatingZoom { await Self.wait(0.05) }
        let zoom = view.zoom
        #expect(!view.autoScales)
        #expect(abs(zoom - host.fit * 1.25 * 1.25) < 1e-3)

        let portrait = view.bounds.size
        host.resize(CGSize(width: portrait.height, height: portrait.width))
        #expect(abs(view.zoom - zoom) < 1e-6, "a zoom the reader chose stays")
        // The tiles' base is the zoom the reader chose, at the screen's
        // density: not the fit's, magnified.
        let expected = PageLayer.renderScale(backing: view.platformBackingScale, zoom: zoom)
        await Self.wait(0.6)
        for _ in 0..<400 where view.livePageLayers.values.contains(where: {
            abs(($0.tiles?.contentsScale ?? 0) - expected) >= 1e-6
        }) {
            await Self.wait(0.05)
        }
        #expect(!view.livePageLayers.isEmpty)
        for layer in view.livePageLayers.values {
            #expect(abs((layer.tiles?.contentsScale ?? 0) - expected) < 1e-6)
        }
    }

    // MARK: - Jumps and restore

    @Test func aJumpBeforeTheFirstLayoutIsApplied() throws {
        let host = try Host { view in view.go(to: PageDestination(pageIndex: 5), addsToHistory: false) }
        let view = host.view
        #expect(view.currentPageIndex == 5)
        let destination = try #require(view.readingDestination)
        #expect(destination.pageIndex == 5 && abs((destination.top ?? 0) - 792) < 0.5, "\(destination)")
    }

    @Test func restoreSurvivesALaterTopInsetChange() throws {
        var finished = false
        let saved = PageDestination(pageIndex: 4, left: 50, top: 400)
        let host = try Host { view in view.restore(to: saved, zoom: nil) { finished = true } }
        let view = host.view
        #expect(finished)
        Self.expectClose(view.readingDestination, saved, within: 0.5, checksLeft: false)

        // The bars' final insets arrive after the first layout.
        host.controller.additionalSafeAreaInsets.top = 100
        host.layout()
        Self.expectClose(view.readingDestination, saved, within: 0.5, checksLeft: false)

        // Once the reader scrolls, the position is theirs.
        view.ios.scrollView.contentOffset.y += 200
        host.controller.additionalSafeAreaInsets.top = 0
        host.layout()
        #expect(view.readingDestination?.top.map { abs($0 - 400) > 10 } == true)
    }

    @Test func restoreKeepsAZoom() throws {
        let saved = PageDestination(pageIndex: 2, left: 100, top: 600)
        let host = try Host { view in view.restore(to: saved, zoom: 2.5) {} }
        let view = host.view
        #expect(abs(view.zoom - 2.5) < 1e-6)
        #expect(!view.autoScales)
        Self.expectClose(view.readingDestination, saved, within: 0.5, checksLeft: false)
    }

    @Test func theBottomInsetIsOnlyForScrollingLayouts() throws {
        let host = try Host()
        let view = host.view
        let safe = view.safeAreaInsets
        view.bottomObscuredHeight = 56
        host.layout()
        #expect(abs(view.ios.scrollView.contentInset.bottom - (safe.bottom + 56)) < 1e-6)
        #expect(abs((view.platformViewport()?.insets.bottom ?? 0) - (safe.bottom + 56)) < 1e-6)

        // Scrolled to the end, then the room goes: settle back to the new end.
        let scrollView = view.ios.scrollView
        scrollView.contentOffset.y = scrollView.contentSize.height - scrollView.bounds.height + scrollView.contentInset.bottom
        view.bottomObscuredHeight = 0
        host.layout()
        #expect(abs(view.ios.scrollView.contentInset.bottom - safe.bottom) < 1e-6)
    }

    // MARK: - Links and taps

    @Test func tapsFollowLinksOrReachTheReader() async throws {
        let host = try Host(document: HayroDocument(data: TestPDF.fetched("basicapi")))
        let view = host.view
        var jumps: [(PageDestination, PageDestination)] = []
        var backgroundTaps = 0
        view.onJump = { from, to, _ in jumps.append((from, to)) }
        view.onBackgroundTap = { backgroundTaps += 1 }

        // "Chapter 1" in the table of contents on page 1.
        let text = try await host.document.text(onPage: 0)
        let range = text.string.range(of: "Chapter")
        #expect(range.location != NSNotFound)
        let quad = try #require(text.quads(for: range).first)
        let point = try host.viewPoint(CGPoint(x: quad.bounds.midX, y: quad.bounds.midY), page: 0)
        let link = try #require(view.link(at: point))
        guard case .goTo(let target) = link.action else {
            Issue.record("not an internal link: \(link.action)")
            return
        }
        #expect(target.pageIndex == 1)

        // Beside the text, in the page's right margin: no link.
        let margin = try host.viewPoint(CGPoint(x: 580, y: 400), page: 0)
        #expect(view.link(at: margin) == nil)
        view.handleTap(at: margin)
        #expect(backgroundTaps == 1 && jumps.isEmpty)

        view.handleTap(at: point)
        #expect(backgroundTaps == 1, "a link tap is not a tap on the page")
        #expect(jumps.count == 1 && jumps.first?.0.pageIndex == 0 && jumps.first?.1.pageIndex == 1)
        #expect(view.currentPageIndex == 1)
    }

    // MARK: - Keys

    /// The view holds a hardware keyboard in every layout (for ⌘F), so the
    /// scroll view's own keyboard scrolling never gets the keys: the view
    /// scrolls for them. Quick arrow presses add up.
    @Test func keysScrollTheScrollingLayouts() throws {
        let host = try Host()
        let view = host.view, scrollView = view.ios.scrollView
        func press(_ input: String, _ modifiers: UIKeyModifierFlags = []) throws {
            let command = try #require(view.keyCommands?.first { $0.input == input && $0.modifierFlags == modifiers },
                                       "a command for \(input)")
            _ = view.perform(command.action)
        }
        let top = scrollView.contentOffset.y
        let bottom = view.layout.span.upperBound * view.zoom - scrollView.bounds.height + scrollView.contentInset.bottom
        #expect(scrollView.clampedOffset(CGPoint(x: 0, y: CGFloat.greatestFiniteMagnitude)).y > bottom + 100,
                "room to scroll on past the end")
        try press(UIKeyCommand.inputDownArrow)
        try press(UIKeyCommand.inputDownArrow)
        #expect(abs((view.ios.keyScrollTarget?.y ?? .nan) - (top + 2 * DocumentView.keyboardLineStep)) < 0.5,
                "two down arrows")

        try press(UIKeyCommand.inputEnd)
        #expect(abs((view.ios.keyScrollTarget?.y ?? .nan) - bottom) < 0.5, "End")

        view.layoutMode = .horizontal
        host.layout()
        let start = scrollView.contentOffset
        try press(UIKeyCommand.inputRightArrow)
        try press(UIKeyCommand.inputDownArrow)
        let target = try #require(view.ios.keyScrollTarget)
        #expect(abs(target.x - (start.x + 2 * DocumentView.keyboardLineStep)) < 0.5 && abs(target.y - start.y) < 0.5,
                "right, then down along a row that fits the height: \(start) → \(target)")
    }

    /// Switching layouts keeps the page, both ways.
    @Test(arguments: [3]) func layoutSwitchKeepsThePage(_ page: Int) throws {
        let host = try Host()
        let view = host.view
        view.go(toPage: page, addsToHistory: false)
        view.layoutMode = .horizontal
        host.layout()
        #expect(view.currentPageIndex == page)
        #expect(view.readingDestination?.pageIndex == page)
        let safe = view.safeAreaInsets, scrollView = view.ios.scrollView
        let height = view.bounds.height - safe.top - safe.bottom
        #expect(abs(view.zoom - min((view.bounds.width - safe.left - safe.right) / 612, height / 792)) < 1e-6)
        let slack = max(height - view.layout.size.height * view.zoom, 0)
        #expect(abs(scrollView.contentOffset.y + safe.top + slack / 2) < 0.5, "\(scrollView.contentOffset.y)")
        scrollView.contentOffset.x += (view.layout.frames[page + 1].minX - view.layout.frames[page].minX) * view.zoom
        #expect(view.currentPageIndex == page + 1)
        view.layoutMode = .continuous
        host.layout()
        #expect(view.currentPageIndex == page + 1)
        #expect(view.readingDestination?.pageIndex == page + 1)
    }

    /// After a jump, until the reader scrolls, the page indicator and the
    /// place Back returns to name the page jumped to: the last page too,
    /// which can't come up to the reading line in a view taller than a page.
    @Test func aJumpNamesThePageJumpedTo() throws {
        let host = try Host()
        let view = host.view
        host.resize(CGSize(width: 400, height: 900))
        let last = try #require(host.view.document?.pageCount) - 1
        var jumps: [(from: PageDestination, to: PageDestination)] = []
        view.onJump = { from, to, _ in jumps.append((from, to)) }
        view.go(toPage: last, addsToHistory: true)
        host.layout()
        #expect(view.currentPageIndex == last)
        view.go(toPage: 0, addsToHistory: true)
        host.layout()
        #expect(jumps.last?.from.pageIndex == last, "Back names \(jumps.last?.from.pageIndex ?? -1)")
    }

    // MARK: - Accessibility

    @Test func pagesAndLinksAreAccessibilityElementsWithLiveFrames() async throws {
        let host = try Host(document: HayroDocument(data: TestPDF.fetched("basicapi")))
        let view = host.view
        _ = try await host.document.text(onPage: 0)
        let elements = try #require(view.accessibilityElements as? [UIAccessibilityElement])
        let page = try #require(elements.first { $0.accessibilityIdentifier == "page.1" })
        #expect(page.accessibilityLabel == "Page 1")
        #expect(page.accessibilityValue?.contains("Content") == true)
        #expect(elements.contains { $0.accessibilityIdentifier == "page.2" })
        let links = elements.filter { $0.accessibilityIdentifier?.hasPrefix("link.1.") == true }
        #expect(links.count == host.document.links(onPage: 0).count)
        #expect(links.contains { $0.accessibilityLabel?.contains("Chapter") == true && $0.accessibilityTraits.contains(.link) })

        // Frames follow the page as it scrolls, without a rebuild.
        let before = page.accessibilityFrame
        #expect(abs(before.width - 595.28 * view.zoom) < 0.5)
        view.ios.scrollView.contentOffset.y += 100
        #expect(abs(page.accessibilityFrame.minY - (before.minY - 100)) < 0.5)
    }
}
#endif
