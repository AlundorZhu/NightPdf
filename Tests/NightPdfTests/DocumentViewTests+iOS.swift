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
/// taps, the paged layout, and the tiles' render base.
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
            self.document = try document ?? HayroDocument(data: TestPDF.sample())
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
            let local = page - view.layoutPages.lowerBound
            let document = viewport.documentPoint(user, page: local)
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
        // document down past the top bar (a small zoom: the gap above the page
        // is shorter on screen than the reading margin).
        #expect(view.readingDestination?.pageIndex == 0)
        let scrollView = view.ios.scrollView
        let readingLineOffset = view.layout.frames[0].minY * view.zoom - scrollView.contentInset.top - Viewport.readingMargin
        #expect(abs(scrollView.contentOffset.y - max(readingLineOffset, -scrollView.contentInset.top)) < 0.5,
                "\(scrollView.contentOffset.y) vs \(readingLineOffset), top \(-scrollView.contentInset.top)")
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

        view.bottomObscuredHeight = 56
        view.layoutMode = .paged
        host.layout()
        #expect(abs((view.platformViewport()?.insets.bottom ?? -1) - safe.bottom) < 1e-6, "paged pages ignore it")
    }

    // MARK: - Links and taps

    @Test func tapsFollowLinksOrReachTheReader() async throws {
        let host = try Host()
        let view = host.view
        var jumps: [(PageDestination, PageDestination)] = []
        var backgroundTaps = 0
        view.onJump = { jumps.append(($0, $1)) }
        view.onBackgroundTap = { backgroundTaps += 1 }

        // "3 Figures" in the table of contents on page 1.
        let text = try await host.document.text(onPage: 0, lane: .interactive)
        let range = text.string.range(of: "Figures")
        #expect(range.location != NSNotFound)
        let quad = try #require(text.quads(for: range).first)
        let point = try host.viewPoint(CGPoint(x: quad.bounds.midX, y: quad.bounds.midY), page: 0)
        let link = try #require(view.link(at: point))
        guard case .goTo(let target) = link.action else {
            Issue.record("not an internal link: \(link.action)")
            return
        }
        #expect(target.pageIndex == 5)

        // Beside the text, in the page's right margin: no link.
        let margin = try host.viewPoint(CGPoint(x: 600, y: 400), page: 0)
        #expect(view.link(at: margin) == nil)
        view.handleTap(at: margin)
        #expect(backgroundTaps == 1 && jumps.isEmpty)

        view.handleTap(at: point)
        #expect(backgroundTaps == 1, "a link tap is not a tap on the page")
        #expect(jumps.count == 1 && jumps.first?.0.pageIndex == 0 && jumps.first?.1.pageIndex == 5)
        #expect(view.currentPageIndex == 5)
    }

    // MARK: - Keys

    /// The view holds a hardware keyboard in every layout (for ⌘F), so the
    /// scroll view's own keyboard scrolling never gets the keys: the view
    /// scrolls for them. Quick arrow presses add up.
    @Test func keysScrollTheScrollingLayouts() async throws {
        for mode in [PageLayout.continuous] {
            let host = try Host(mode: mode)
            let view = host.view, scrollView = view.ios.scrollView
            func press(_ input: String, _ modifiers: UIKeyModifierFlags = []) throws {
                let command = try #require(view.keyCommands?.first { $0.input == input && $0.modifierFlags == modifiers },
                                           "\(mode): a command for \(input)")
                _ = view.perform(command.action)
            }
            let top = scrollView.contentOffset.y
            let bottom = scrollView.clampedOffset(CGPoint(x: 0, y: CGFloat.greatestFiniteMagnitude)).y
            try press(UIKeyCommand.inputDownArrow)
            try press(UIKeyCommand.inputDownArrow)
            await Self.wait(0.6)
            #expect(abs(scrollView.contentOffset.y - (top + 2 * DocumentView.keyboardLineStep)) < 0.5,
                    "\(mode): two down arrows")

            try press(UIKeyCommand.inputEnd)
            await Self.wait(0.6)
            #expect(abs(scrollView.contentOffset.y - bottom) < 0.5, "\(mode): End")
        }
    }

    // MARK: - Paged

    @Test func pagedShowsJumpsAndStepsAndZoomsPerPage() async throws {
        let host = try Host(mode: .paged)
        let view = host.view
        #expect(view.currentPageIndex == 0)
        let pager = try #require(view.ios.pager)
        #expect(view.ios.scrollView.isHidden)
        #expect(view.platformContainerLayer == nil)

        view.go(to: PageDestination(pageIndex: 6), addsToHistory: false)
        #expect(view.currentPageIndex == 6)
        #expect(abs(pager.contentOffset.x - 6 * pager.bounds.width) < 0.5)
        let cell = try #require(pager.cell(showing: 6))
        #expect(cell.pageLayer === view.livePageLayers[6])
        #expect(pager.cell(showing: 5) != nil && pager.cell(showing: 7) != nil, "neighbours ready to swipe to")

        // The whole page fits between the safe area's edges.
        let safe = view.safeAreaInsets
        let available = CGSize(width: view.bounds.width - safe.left - safe.right,
                               height: view.bounds.height - safe.top - safe.bottom)
        let fit = min(available.width / 612, available.height / 792)
        #expect(abs(view.zoom - fit) < 1e-6)

        view.step(forward: true)
        for _ in 0..<400 where view.currentPageIndex != 7 || abs(pager.contentOffset.x - 7 * pager.bounds.width) >= 0.5 {
            await Self.wait(0.05)
        }
        #expect(view.currentPageIndex == 7)
        view.step(forward: false)
        for _ in 0..<400 where view.currentPageIndex != 6 || abs(pager.contentOffset.x - 6 * pager.bounds.width) >= 0.5 {
            await Self.wait(0.05)
        }
        #expect(view.currentPageIndex == 6)

        // Double-tap zooms the page shown, and back.
        let middle = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        view.toggleZoom(at: middle)
        for _ in 0..<400 where view.platformIsAnimatingZoom { await Self.wait(0.05) }
        #expect(abs(view.zoom - 2 * fit) < 1e-3 && !view.autoScales)
        view.toggleZoom(at: middle)
        for _ in 0..<400 where view.platformIsAnimatingZoom { await Self.wait(0.05) }
        #expect(abs(view.zoom - fit) < 1e-6 && view.autoScales)
    }

    /// Search on a zoomed-in page shows the match, wherever it is on the page.
    @Test func pagedSearchRevealsTheMatchOnAZoomedPage() async throws {
        let host = try Host(mode: .paged)
        let view = host.view
        view.go(toPage: 2, addsToHistory: false)
        let cell = try #require(view.ios.pager?.cell(showing: 2))
        cell.setZoom(4 * cell.zoomScale)
        view.didEndZooming()
        cell.contentOffset = cell.clampedOffset(CGPoint(x: -CGFloat.infinity, y: -CGFloat.infinity))
        let text = try await host.document.text(onPage: 2, lane: .interactive)
        // Every character but line breaks, and where it sits.
        let items = (0..<text.string.length).compactMap { offset -> (range: NSRange, quad: Quad)? in
            let range = NSRange(location: offset, length: 1)
            guard text.string.character(at: offset) != 0x0A, let quad = text.quads(for: range).first else { return nil }
            return (range, quad)
        }
        let low = try #require(items.min { $0.quad.bounds.midY < $1.quad.bounds.midY })
        let high = try #require(items.max { $0.quad.bounds.midY < $1.quad.bounds.midY })

        func shows(_ item: (range: NSRange, quad: Quad)) throws -> Bool {
            let viewport = try #require(view.platformViewport())
            return viewport.unobscured.contains(viewport.documentRect(item.quad.bounds, page: 0))
        }
        #expect(try !shows(low))
        for item in [low, high, low] {
            view.reveal(page: 2, range: item.range)
            for _ in 0..<400 where try !shows(item) {
                await Self.wait(0.05)
            }
            #expect(try shows(item), "\(item.range)")
        }
        #expect(view.currentPageIndex == 2 && !view.autoScales)
    }

    /// The neighbours of the page shown sit in their own cells: a zoom on
    /// the page shown leaves their tiles at their fit, and a memory warning
    /// drops their tiles but not the shown page's.
    @Test func pagedNeighboursAreNotOnScreen() throws {
        let host = try Host(mode: .paged)
        let view = host.view
        view.go(toPage: 3, addsToHistory: false)
        let cell = try #require(view.ios.pager?.cell(showing: 3))
        let current = try #require(view.livePageLayers[3])
        let neighbours = try [2, 4].map { try #require(view.livePageLayers[$0]) }
        let base = view.renderScale(forPage: 4)
        for neighbour in neighbours {
            #expect(abs((neighbour.tiles?.contentsScale ?? 0) - base) < 1e-6)
        }
        cell.setZoom(3 * cell.zoomScale)
        view.didEndZooming()
        #expect((current.tiles?.contentsScale ?? 0) > 2 * base, "the page shown follows the zoom")
        for neighbour in neighbours {
            #expect(abs((neighbour.tiles?.contentsScale ?? 0) - base) < 1e-6, "page \(neighbour.pageIndex) stays at its fit")
        }

        let shownTiles = current.tiles
        let neighbourTiles = neighbours.map(\.tiles)
        view.releaseMemory()
        #expect(current.tiles === shownTiles)
        for (neighbour, tiles) in zip(neighbours, neighbourTiles) {
            #expect(neighbour.tiles !== tiles, "page \(neighbour.pageIndex) dropped its tiles")
        }
    }

    /// Switching layouts keeps the page, both ways.
    @Test(arguments: [3]) func layoutSwitchKeepsThePage(_ page: Int) throws {
        let host = try Host()
        let view = host.view
        view.go(toPage: page, addsToHistory: false)
        view.layoutMode = .paged
        host.layout()
        #expect(view.currentPageIndex == page)
        view.layoutMode = .continuous
        host.layout()
        #expect(view.currentPageIndex == page)
        #expect(view.ios.pager == nil)
        #expect(view.readingDestination?.pageIndex == page)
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
        view.onJump = { jumps.append(($0, $1)) }
        view.go(toPage: last, addsToHistory: true)
        host.layout()
        #expect(view.currentPageIndex == last)
        view.go(toPage: 0, addsToHistory: true)
        host.layout()
        #expect(jumps.last?.from.pageIndex == last, "Back names \(jumps.last?.from.pageIndex ?? -1)")
    }

    // MARK: - Accessibility

    @Test func pagesAndLinksAreAccessibilityElementsWithLiveFrames() async throws {
        let host = try Host()
        let view = host.view
        _ = try await host.document.text(onPage: 0, lane: .interactive)
        let elements = try #require(view.accessibilityElements as? [UIAccessibilityElement])
        let page = try #require(elements.first { $0.accessibilityIdentifier == "page.1" })
        #expect(page.accessibilityLabel == "Page 1")
        #expect(page.accessibilityValue?.contains("Contents") == true)
        #expect(elements.contains { $0.accessibilityIdentifier == "page.2" })
        let links = elements.filter { $0.accessibilityIdentifier?.hasPrefix("link.1.") == true }
        #expect(links.count == host.document.links(onPage: 0).count)
        #expect(links.contains { $0.accessibilityLabel?.contains("Figures") == true && $0.accessibilityTraits.contains(.link) })

        // Frames follow the page as it scrolls, without a rebuild.
        let before = page.accessibilityFrame
        #expect(abs(before.width - 612 * view.zoom) < 0.5)
        view.ios.scrollView.contentOffset.y += 100
        #expect(abs(page.accessibilityFrame.minY - (before.minY - 100)) < 0.5)
    }
}
#endif
