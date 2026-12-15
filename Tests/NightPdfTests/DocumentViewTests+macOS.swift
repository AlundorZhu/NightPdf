//
//  DocumentViewTests+macOS.swift
//  NightPdfTests
//

#if os(macOS)
import AppKit
import Testing
@testable import NightPdf

/// The Mac document view in a real (offscreen) window: fit and refit,
/// restores and jumps, the paged layout, keys, mouse selection and Copy,
/// links, zoom, accessibility and printing.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct MacDocumentViewTests {
    /// A document view in a titled window that is never shown.
    @MainActor final class Harness {
        let window: NSWindow
        let view: DocumentView

        init(_ data: Data, size: CGSize = CGSize(width: 800, height: 600), layout: PageLayout = .continuous,
             before: (DocumentView) -> Void = { _ in }) throws {
            window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            view = DocumentView(frame: CGRect(origin: .zero, size: size))
            view.document = try HayroDocument(data: data)
            view.layoutMode = layout
            before(view)
            window.contentView = view
            layOut()
        }

        func layOut() {
            view.mac.scrollView.needsLayout = true
            view.layoutSubtreeIfNeeded()
        }

        func resize(_ size: CGSize) {
            window.setContentSize(size)
            layOut()
        }

        var viewport: Viewport {
            get throws { try #require(view.platformViewport()) }
        }

        func fit() throws -> CGFloat {
            let fit = try viewport.fit
            return try #require(fit)
        }

        /// A point on a page (user space) in window coordinates.
        func windowPoint(page: Int, _ user: CGPoint) throws -> CGPoint {
            let document = try viewport.documentPoint(user, page: page - view.layoutPages.lowerBound)
            return view.mac.contentView.convert(document, to: nil)
        }

        func mouse(_ type: NSEvent.EventType, at point: CGPoint, clicks: Int = 1,
                   flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags,
                                            timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                            clickCount: clicks, pressure: 1))
        }

        func click(_ point: CGPoint, clicks: Int = 1, flags: NSEvent.ModifierFlags = []) throws {
            view.mac.contentView.mouseDown(with: try mouse(.leftMouseDown, at: point, clicks: clicks, flags: flags))
            view.mac.contentView.mouseUp(with: try mouse(.leftMouseUp, at: point, clicks: clicks, flags: flags))
        }

        func drag(from start: CGPoint, to end: CGPoint) throws {
            let content = view.mac.contentView
            content.mouseDown(with: try mouse(.leftMouseDown, at: start))
            for step in 1...4 {
                let t = CGFloat(step) / 4
                content.mouseDragged(with: try mouse(.leftMouseDragged, at: CGPoint(x: start.x + (end.x - start.x) * t,
                                                                                    y: start.y + (end.y - start.y) * t)))
            }
            content.mouseUp(with: try mouse(.leftMouseUp, at: end))
        }

        func key(_ code: UInt16, _ character: Int, flags: NSEvent.ModifierFlags = []) throws {
            let characters = String(Character(UnicodeScalar(UInt32(character))!))
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                                      timestamp: ProcessInfo.processInfo.systemUptime,
                                                      windowNumber: window.windowNumber, context: nil,
                                                      characters: characters, charactersIgnoringModifiers: characters,
                                                      isARepeat: false, keyCode: code))
            view.mac.contentView.keyDown(with: event)
        }

        /// The sample's page 1 text, loaded.
        func text(onPage page: Int) async throws -> PageText {
            try await #require(view.document).text(onPage: page, lane: .interactive)
        }
    }

    static func sample() throws -> Data { try TestPDF.sample() }

    /// 200 x 100 points: a black square at the top left, a gray one at the top right.
    static let markers = TestPDF.make(
        pages: ["<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] /Contents {0} 0 R >>"],
        extras: [[TestPDF.stream("0 g 0 80 20 20 re f 0.5 g 180 80 20 20 re f")]])

    static func close(_ a: CGFloat, _ b: CGFloat, _ tolerance: CGFloat = 0.5) -> Bool {
        abs(a - b) <= tolerance
    }

    // MARK: - Fit, layers, refit, restore

    @Test func firstLayoutFitsTheWidthAndShowsTheFirstPage() throws {
        let harness = try Harness(Self.sample())
        let view = harness.view
        let viewport = try harness.viewport
        let fit = try #require(viewport.fit)
        #expect(Self.close(view.zoom, fit, 1e-6) && view.autoScales)
        #expect(Self.close(fit, viewport.size.width / 612, 1e-6))
        #expect(view.currentPageIndex == 0)
        #expect(Self.close(view.mac.clipView.bounds.minY, 0, 0.01), "scrolled to the top")
        // The zoom range around the fit (E7).
        #expect(Self.close(view.mac.scrollView.minMagnification, 0.1 * fit, 1e-6))
        #expect(Self.close(view.mac.scrollView.maxMagnification, 12 * fit, 1e-6))
        // The render base follows the fit (E4).
        let layer = try #require(view.livePageLayers[0])
        #expect(Self.close(layer.tiles?.contentsScale ?? 0, view.platformBackingScale * fit * 1.01, 1e-9))
    }

    /// Page 0's layer sits at the top of the flipped content view, framed by
    /// the layout as it is (y down), and renders the right way up through
    /// the real scroll view hierarchy.
    @Test func pageLayersAreTopDownInTheRealHierarchy() throws {
        let harness = try Harness(Self.markers, size: CGSize(width: 400, height: 300))
        let view = harness.view
        let layer = try #require(view.livePageLayers[0])
        #expect(layer.superlayer === view.mac.contentView.layer)
        #expect(layer.frame == view.layout.frames[0] && layer.frame.minY == 6)
        let zoom = view.zoom
        #expect(Self.close(zoom, 2, 1e-6))

        // Draw the whole window's layer tree and look at the markers.
        let root = try #require(harness.window.contentView?.layer)
        let width = Int(root.bounds.width), height = Int(root.bounds.height)
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        CATransaction.flush()
        root.render(in: context)
        let pixels = TestPDF.rgba(try #require(context.makeImage()))
        func pixel(_ x: CGFloat, _ y: CGFloat) -> (UInt8, UInt8, UInt8) {
            let offset = (Int(y) * width + Int(x)) * 4
            return (pixels[offset], pixels[offset + 1], pixels[offset + 2])
        }
        // Screen points from the top-left: the page starts 6 × 2 down.
        let top: CGFloat = 12
        let black = pixel(20, top + 20), gray = pixel(380, top + 20), white = pixel(200, top + 150)
        #expect(max(black.0, black.1, black.2) < 40, "top left \(black)")
        #expect((100...160).contains(gray.0), "top right \(gray)")
        #expect(min(white.0, white.1, white.2) > 215, "lower middle \(white)")
    }

    @Test func resizingRefitsAndKeepsTheReadingSpot() throws {
        let harness = try Harness(Self.sample())
        let view = harness.view
        view.go(to: PageDestination(pageIndex: 3, left: 72, top: 500), addsToHistory: false)
        let before = try #require(view.readingDestination)
        #expect(before.pageIndex == 3 && Self.close(before.top ?? 0, 500, 1))
        harness.resize(CGSize(width: 1000, height: 700))
        let refit = try harness.fit()
        #expect(Self.close(view.zoom, refit, 1e-6) && view.autoScales)
        let after = try #require(view.readingDestination)
        #expect(after.pageIndex == 3 && abs((after.top ?? 0) - 500) < 1, "\(after)")
    }

    @Test func aChosenZoomIsKeptOnResize() throws {
        let harness = try Harness(Self.sample())
        let view = harness.view
        let fit = view.zoom
        view.zoomIn()
        #expect(Self.close(view.zoom, fit * 1.25, 1e-6) && !view.autoScales)
        harness.resize(CGSize(width: 1000, height: 700))
        #expect(Self.close(view.zoom, fit * 1.25, 1e-6) && !view.autoScales)
        let newFit = try harness.fit()
        #expect(Self.close(view.mac.scrollView.minMagnification, 0.1 * newFit, 1e-6))
        view.zoomToFit()
        let fitNow = try harness.fit()
        #expect(view.autoScales && Self.close(view.zoom, fitNow, 1e-6))
        view.zoomToActualSize()
        #expect(Self.close(view.zoom, 1, 1e-6))
        for _ in 0..<40 { view.zoomOut() }
        let lowest = 0.1 * (try harness.fit())
        #expect(Self.close(view.zoom, lowest, 1e-6), "clamped to the range")

        let clip = view.mac.clipView
        let viewport = try harness.viewport
        let least = viewport.clamped(CGPoint(x: -CGFloat.greatestFiniteMagnitude, y: viewport.origin.y)).x
        let most = viewport.clamped(CGPoint(x: CGFloat.greatestFiniteMagnitude, y: viewport.origin.y)).x
        let centred = clip.bounds.minX
        #expect(least < centred - 1 && centred + 1 < most, "room to move either way: \(least) \(centred) \(most)")
        for (wheel, count) in [(-100, 1), (-400, 100), (400, 100), (-100, 1)] as [(Int32, Int)] {
            let before = clip.bounds.minX
            for _ in 0..<count {
                let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 0,
                                                 wheel2: wheel, wheel3: 0))
                view.mac.scrollView.scrollWheel(with: try #require(NSEvent(cgEvent: event)))
            }
            let x = clip.bounds.minX
            #expect(wheel < 0 ? x > before : x < before, "moved sideways by \(wheel) × \(count): \(before) → \(x)")
            #expect(x >= least - 0.01 && x <= most + 0.01, "within \(least)...\(most): \(x)")
            if count > 1 {
                #expect(Self.close(x, wheel < 0 ? most : least, 0.01), "pushed to the side: \(x)")
            }
        }
        let placed = clip.bounds.minX
        #expect(!Self.close(placed, centred, 1), "off centre")
        harness.layOut()
        #expect(Self.close(clip.bounds.minX, placed, 0.01), "a layout pass keeps it where it was put")
    }

    @Test func jumpsAndRestoresBeforeTheFirstLayoutWait() throws {
        var finished = false
        let destination = PageDestination(pageIndex: 5, left: 72, top: 400)
        let harness = try Harness(Self.sample()) { view in
            view.restore(to: destination, zoom: 1.5) { finished = true }
            #expect(!finished)
        }
        let view = harness.view
        #expect(finished)
        #expect(Self.close(view.zoom, 1.5, 1e-6) && !view.autoScales)
        // On the reading line; x stays where the zoom put it (the page is in view).
        let shown = try #require(view.readingDestination)
        #expect(shown.pageIndex == 5 && Self.close(shown.top ?? 0, 400, 0.5), "\(shown)")
        #expect(view.currentPageIndex == 5)

        let jumped = try Harness(Self.sample()) { view in
            view.go(to: PageDestination(pageIndex: 7), addsToHistory: false)
        }
        #expect(jumped.view.currentPageIndex == 7)
    }

    /// The toolbar's inset can arrive after the first layout; a restored
    /// spot is put back on the reading line below it.
    @Test func restoreSurvivesALaterTopInset() throws {
        let destination = PageDestination(pageIndex: 2, left: 72, top: 600)
        let harness = try Harness(Self.sample()) { view in
            view.restore(to: destination, zoom: nil) {}
        }
        let view = harness.view
        let scrollView = view.mac.scrollView
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(top: 100, left: 0, bottom: 0, right: 0)
        harness.layOut()
        let top = try harness.viewport.insets.top
        #expect(top == 100)
        let shown = try #require(view.readingDestination)
        #expect(shown.pageIndex == 2 && Self.close(shown.top ?? 0, 600, 0.5), "\(shown)")

        // Once the reader scrolls, the spot is theirs: a later inset change
        // keeps the text under the bar where it is (AppKit's own behaviour).
        try harness.key(125, NSDownArrowFunctionKey)
        let scrolled = try #require(view.readingDestination)
        #expect(scrolled.top != shown.top)
        scrollView.contentInsets = NSEdgeInsets(top: 50, left: 0, bottom: 0, right: 0)
        harness.layOut()
        let kept = try #require(view.readingDestination)
        #expect(kept.pageIndex == scrolled.pageIndex && Self.close(kept.top ?? 0, scrolled.top ?? 0, 1), "\(kept)")
    }

    // MARK: - Render base

    @Test func backingScaleChangeReplacesTiles() throws {
        let harness = try Harness(Self.sample())
        let view = harness.view
        let fit = try harness.fit()
        let layer = try #require(view.livePageLayers[0])
        let tiles = layer.tiles
        let backing: CGFloat = view.platformBackingScale == 3 ? 2 : 3
        view.mac.backingScale = backing
        view.viewDidChangeBackingProperties()
        #expect(layer.tiles !== tiles)
        #expect(Self.close(layer.tiles?.contentsScale ?? 0, backing * fit * 1.01, 1e-9))
    }

    // MARK: - Zoom

    /// Core Animation's tile bitmaps take the window's colour space; hayro
    /// renders straight into them only when that is sRGB, so the document
    /// view's window is, on a wide-gamut screen too.
    @Test func theWindowIsSRGBSoTilesRenderInPlace() throws {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.colorSpace = .displayP3
        let view = DocumentView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        view.document = try HayroDocument(data: Self.sample())
        window.contentView = view
        #expect(window.colorSpace == .sRGB)
    }

    @Test func smartMagnifyTogglesBetweenFitAndTwiceIt() throws {
        let harness = try Harness(Self.sample())
        let view = harness.view
        let fit = view.zoom
        let point = try harness.windowPoint(page: 0, CGPoint(x: 300, y: 600))
        let event = try harness.mouse(.leftMouseDown, at: point)
        let documentBefore = view.mac.contentView.convert(point, from: nil)
        view.mac.contentView.smartMagnify(with: event)
        #expect(Self.close(view.zoom, 2 * fit, 1e-6) && !view.autoScales)
        // The point stays under the pointer.
        let documentAfter = view.mac.contentView.convert(point, from: nil)
        #expect(Self.close(documentBefore.y, documentAfter.y, 1), "\(documentBefore) \(documentAfter)")
        view.mac.contentView.smartMagnify(with: event)
        #expect(Self.close(view.zoom, fit, 1e-6) && view.autoScales)
    }

    @Test func equalsKeyZoomsIn() throws {
        let harness = try Harness(Self.sample())
        let view = harness.view
        let fit = view.zoom
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                                  timestamp: 0, windowNumber: harness.window.windowNumber, context: nil,
                                                  characters: "=", charactersIgnoringModifiers: "=", isARepeat: false,
                                                  keyCode: 24))
        #expect(view.mac.contentView.performKeyEquivalent(with: event))
        #expect(Self.close(view.zoom, fit * 1.25, 1e-6))
    }

    // MARK: - Keys and the paged layout

    @Test func keysScrollByLinesAndScreens() throws {
        let harness = try Harness(Self.sample())
        let view = harness.view
        let zoom = view.zoom
        let clip = view.mac.clipView
        let start = clip.bounds.minY
        try harness.key(121, NSPageDownFunctionKey)
        let visible = try harness.viewport.unobscured.height
        #expect(Self.close(clip.bounds.minY - start, visible - 40 / zoom, 0.01), "page down: a screen less a line")
        let afterPage = clip.bounds.minY
        try harness.key(125, NSDownArrowFunctionKey)
        #expect(Self.close(clip.bounds.minY - afterPage, 40 / zoom, 0.01), "arrow: a line")
        try harness.key(49, 0x20)
        #expect(Self.close(clip.bounds.minY - afterPage, 40 / zoom + visible - 40 / zoom, 0.01), "space: a screen")
        try harness.key(49, 0x20, flags: .shift)
        #expect(Self.close(clip.bounds.minY - afterPage, 40 / zoom, 0.01), "shift-space: back")
        try harness.key(119, NSEndFunctionKey)
        #expect(view.currentPageIndex == 8)
        try harness.key(115, NSHomeFunctionKey)
        #expect(view.currentPageIndex == 0 && Self.close(clip.bounds.minY, 0, 0.01))
    }

    @Test func pagedLayoutShowsAndTurnsPages() throws {
        let harness = try Harness(Self.sample(), layout: .paged)
        let view = harness.view
        #expect(view.layoutPages == 0..<1 && view.livePageLayers.keys.sorted() == [0])
        let viewport = try harness.viewport
        let fit = try #require(viewport.fit)
        #expect(Self.close(view.zoom, fit, 1e-6))
        // The whole page fits, centred, with no room to scroll.
        #expect(view.layout.frames[0].height * fit <= viewport.size.height + 0.5)
        let clip = view.mac.clipView
        let pageTop = (view.layout.frames[0].minY - clip.bounds.minY) * fit
        let pageBottom = viewport.size.height - (view.layout.frames[0].maxY - clip.bounds.minY) * fit
        #expect(Self.close(pageTop, pageBottom, 1), "\(pageTop) \(pageBottom)")

        view.go(to: PageDestination(pageIndex: 4), addsToHistory: true)
        #expect(view.currentPageIndex == 4 && view.layoutPages == 4..<5)
        #expect(view.livePageLayers.keys.sorted() == [4])
        try harness.key(124, NSRightArrowFunctionKey)
        #expect(view.currentPageIndex == 5)
        try harness.key(123, NSLeftArrowFunctionKey)
        try harness.key(123, NSLeftArrowFunctionKey)
        #expect(view.currentPageIndex == 3)
        // Page Down on a page that fits turns it.
        try harness.key(121, NSPageDownFunctionKey)
        #expect(view.currentPageIndex == 4)

        // Scrolling on past the page's end turns it too.
        let wheel = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -100,
                                         wheel2: 0, wheel3: 0))
        let event = try #require(NSEvent(cgEvent: wheel))
        view.mac.scrollView.scrollWheel(with: event)
        #expect(view.currentPageIndex == 5)

        // Back to scrolling: the same page, at its top, fitted to the width.
        view.layoutMode = .continuous
        harness.layOut()
        #expect(view.currentPageIndex == 5 && view.layoutPages == 0..<9)
        let refit = try harness.fit()
        #expect(Self.close(view.zoom, refit, 1e-6))
    }

    /// Zoomed in, the paged layout's search shows the match, not the page's
    /// top-left: on another page, again on the same page, and after a resize.
    @Test func pagedSearchRevealsTheMatchWhenZoomedIn() async throws {
        let harness = try Harness(Self.sample(), layout: .paged)
        let view = harness.view
        for _ in 0..<4 { view.zoomIn() }
        harness.layOut()
        #expect(view.zoom > 2 * (try harness.fit()))
        let text = try await harness.text(onPage: 2)
        // Every character but line breaks, and where it sits.
        let items = (0..<text.string.length).compactMap { offset -> (range: NSRange, quad: Quad)? in
            let range = NSRange(location: offset, length: 1)
            guard text.string.character(at: offset) != 0x0A, let quad = text.quads(for: range).first else { return nil }
            return (range, quad)
        }
        // The lowest item on the page, and the highest.
        let low = try #require(items.min { $0.quad.bounds.midY < $1.quad.bounds.midY })
        let high = try #require(items.max { $0.quad.bounds.midY < $1.quad.bounds.midY })

        func shows(_ item: (range: NSRange, quad: Quad)) throws -> Bool {
            let viewport = try harness.viewport
            return viewport.unobscured.contains(viewport.documentRect(item.quad.bounds, page: 0))
        }
        func reveal(_ item: (range: NSRange, quad: Quad)) async throws -> Bool {
            view.reveal(page: 2, range: item.range)
            for _ in 0..<100 {
                if view.currentPageIndex == 2, try shows(item) { return true }
                try await Task.sleep(for: .milliseconds(20))
            }
            return false
        }
        #expect(try await reveal(low), "another page")
        #expect(view.layoutPages == 2..<3)
        #expect(try await reveal(high), "the same page, higher up")
        #expect(try await reveal(low), "the same page, lower down")
        harness.resize(CGSize(width: 820, height: 620))
        #expect(try shows(low), "a layout pass keeps it (no anchor at the page's top)")
    }

    // MARK: - Mouse: links and selection

    /// The link to section 3 in the sample's table of contents.
    func figuresLink(_ view: DocumentView) async throws -> PageLink {
        let document = try #require(view.document)
        let text = try await document.text(onPage: 0, lane: .interactive)
        return try #require(document.links(onPage: 0).first { DocumentView.label(of: $0, text: text).contains("Figures") })
    }

    @Test func clickingALinkFollowsItWithHistory() async throws {
        let harness = try Harness(Self.sample())
        let view = harness.view
        let link = try await figuresLink(view)
        guard case .goTo(let target) = link.action else { Issue.record("not an internal link"); return }
        let point = try harness.windowPoint(page: 0, CGPoint(x: link.rect.midX, y: link.rect.midY))
        #expect(view.link(at: view.viewPoint(forWindowPoint: point)) == link)
        var jumps: [(PageDestination, PageDestination)] = []
        view.onJump = { jumps.append(($0, $1)) }
        try harness.click(point)
        #expect(jumps.count == 1 && jumps.first?.1.pageIndex == target.pageIndex)
        #expect(view.currentPageIndex == target.pageIndex)
        #expect(view.selectedText == nil)
    }

    /// Until the reader scrolls, the page jumped to is the current page and
    /// where the next jump comes back from: the last page too (which can't
    /// come up to the reading line).
    @Test func theJumpedToPageStaysTheCurrentOneUntilAScroll() throws {
        let harness = try Harness(TestPDF.long(pages: 12))
        let view = harness.view
        let page = 2
        var jumps: [(from: PageDestination, to: PageDestination)] = []
        view.onJump = { jumps.append(($0, $1)) }
        view.go(toPage: page, addsToHistory: true)
        harness.layOut()
        #expect(view.currentPageIndex == page, "the indicator names the page jumped to")
        view.go(toPage: 0, addsToHistory: true)
        #expect(jumps.last?.from.pageIndex == page, "Back returns to it")

        view.go(toPage: 11, addsToHistory: false)
        harness.layOut()
        #expect(view.currentPageIndex == 11, "the last page")

        // A scroll: the reading line's page again.
        view.userDidInteract()
        let clip = view.mac.clipView
        clip.scroll(to: CGPoint(x: clip.bounds.minX, y: view.layout.frames[10].midY))
        harness.layOut()
        #expect(view.currentPageIndex == 10)
    }

    @Test func dragSelectsAndCopyWritesTheText() async throws {
        let harness = try Harness(Self.sample())
        let view = harness.view
        view.go(toPage: 1, addsToHistory: false)
        let text = try await harness.text(onPage: 1)
        let pasteboard = NSPasteboard(name: .init("NightPdfTests.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        view.mac.pasteboard = pasteboard

        try harness.drag(from: harness.windowPoint(page: 1, CGPoint(x: 150, y: 700)),
                         to: harness.windowPoint(page: 1, CGPoint(x: 300, y: 660)))
        let start = try #require(text.offset(at: CGPoint(x: 150, y: 700), nearest: true))
        let end = try #require(text.offset(at: CGPoint(x: 300, y: 660), nearest: true))
        let expected = text.string.substring(with: NSRange(location: start, length: end - start))
        #expect(view.selectedText == expected)
        #expect(view.livePageLayers[1]?.selection.path != nil, "drawn")
        #expect(view.mac.contentView.validateMenuItem(NSMenuItem(title: "Copy", action: #selector(DocumentContentView.copy(_:)),
                                                                 keyEquivalent: "")))
        view.mac.contentView.copy(nil)
        #expect(pasteboard.string(forType: .string) == expected)

        // Services get the same text.
        let services = NSPasteboard(name: .init("NightPdfTests.\(UUID().uuidString)"))
        defer { services.releaseGlobally() }
        #expect(view.mac.contentView.validRequestor(forSendType: .string, returnType: nil) != nil)
        #expect(view.mac.contentView.writeSelection(to: services, types: [.string]))
        #expect(services.string(forType: .string) == expected)

        // A click clears it.
        try harness.click(harness.windowPoint(page: 1, CGPoint(x: 300, y: 400)))
        #expect(view.selectedText == nil && view.livePageLayers[1]?.selection.path == nil)
    }

    @Test func doubleAndTripleClicksSelectWordsAndLines() async throws {
        let harness = try Harness(Self.sample())
        let view = harness.view
        view.go(toPage: 1, addsToHistory: false)
        let text = try await harness.text(onPage: 1)
        let lorem = text.string.range(of: "Lorem")
        let quad = try #require(text.quads(for: lorem).first)
        // Right half of the word's last letter: still the word.
        let point = try harness.windowPoint(page: 1, CGPoint(x: quad.bounds.maxX - 1, y: quad.bounds.midY))
        try harness.click(point, clicks: 2)
        #expect(view.selectedText == "Lorem")
        try harness.click(point, clicks: 3)
        let line = try #require(view.selectedText)
        #expect(line.hasPrefix("Lorem ipsum dolor sit amet") && line.hasSuffix("placerat"))
        // Shift-click extends.
        try harness.click(try harness.windowPoint(page: 1, CGPoint(x: 150, y: 700)), clicks: 2)
        try harness.click(try harness.windowPoint(page: 1, CGPoint(x: 300, y: 660)), flags: .shift)
        #expect(view.selectedText?.contains("consectetuer adipiscing elit") == true)
    }

    @Test func selectAllCopiesEveryPage() async throws {
        let harness = try Harness(Self.sample())
        let view = harness.view
        let pasteboard = NSPasteboard(name: .init("NightPdfTests.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        view.mac.pasteboard = pasteboard
        view.mac.contentView.selectAll(nil)
        view.mac.contentView.copy(nil)
        let last = try await harness.text(onPage: 8)
        for _ in 0..<100 where pasteboard.string(forType: .string) == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        let copied = try #require(pasteboard.string(forType: .string))
        #expect(copied.hasSuffix(last.string as String))
        let first = try await harness.text(onPage: 0)
        #expect(copied.hasPrefix(first.string as String))
    }

    /// Services load the selection's text on the main thread at once, so a
    /// longer selection (Select All in a long document) is for Copy only.
    @Test func servicesTakeSelectionsOfAtMostFiftyPages() throws {
        let harness = try Harness(TestPDF.text(pages: (1...60).map { "Page \($0)" }))
        let view = harness.view, content = view.mac.contentView
        let services = NSPasteboard(name: .init("NightPdfTests.\(UUID().uuidString)"))
        defer { services.releaseGlobally() }
        content.selectAll(nil)
        #expect(view.canCopy)
        #expect(content.validRequestor(forSendType: .string, returnType: nil) == nil)
        #expect(!content.writeSelection(to: services, types: [.string]))

        let start = TextPosition(page: 0, offset: 0), end = TextPosition(page: 49, offset: .max)
        view.setSelection(MacTextSelection(anchor: start...start, head: end...end, granularity: .character))
        #expect(content.validRequestor(forSendType: .string, returnType: nil) != nil)
        #expect(content.writeSelection(to: services, types: [.string]))
        let sent = try #require(services.string(forType: .string))
        #expect(sent.contains("Page 1") && sent.contains("Page 50") && !sent.contains("Page 51"))
    }

    @Test func contextMenuOffersCopyLookUpAndZoom() async throws {
        let harness = try Harness(Self.sample())
        let view = harness.view
        view.go(toPage: 1, addsToHistory: false)
        let text = try await harness.text(onPage: 1)
        let quad = try #require(text.quads(for: text.string.range(of: "Lorem")).first)
        let point = try harness.windowPoint(page: 1, CGPoint(x: quad.bounds.midX, y: quad.bounds.midY))
        let menu = try #require(view.mac.contentView.menu(for: try harness.mouse(.rightMouseDown, at: point)))
        #expect(menu.items.map(\.title) == ["Copy", "Look Up “Lorem”", "", "Zoom In", "Zoom Out", "Actual Size", "Zoom to Fit"])
    }

    // MARK: - Scrollers and colors

    /// At the fit nothing scrolls sideways and no horizontal scroller shows,
    /// whatever the width (rounding used to leave one in some); zoomed in,
    /// it comes back. The paged layout's page that fits has no vertical one.
    @Test func scrollersOnlyWhereThereIsSomewhereToScroll() throws {
        let harness = try Harness(Self.sample())
        let view = harness.view, scrollView = view.mac.scrollView
        for width in stride(from: 560, through: 1200, by: 20) {
            harness.resize(CGSize(width: width, height: 700))
            #expect(!scrollView.hasHorizontalScroller && scrollView.hasVerticalScroller, "at \(width)")
            let x = view.mac.clipView.bounds.minX
            try harness.key(124, NSRightArrowFunctionKey)
            #expect(Self.close(view.mac.clipView.bounds.minX, x, 1e-6), "nothing to scroll sideways at \(width)")
        }
        view.zoomIn()
        #expect(scrollView.hasHorizontalScroller)
        view.zoomToFit()
        #expect(!scrollView.hasHorizontalScroller)

        let paged = try Harness(Self.sample(), layout: .paged)
        let pagedScrollView = paged.view.mac.scrollView
        #expect(!pagedScrollView.hasVerticalScroller && !pagedScrollView.hasHorizontalScroller)
        paged.view.zoomIn()
        paged.layOut()
        #expect(pagedScrollView.hasVerticalScroller)
    }

    /// The selection over each paper, composited: clearly off the paper,
    /// with the text under it still far from both. On light pages in a key
    /// window, white paper turns exactly the system's highlight color.
    @Test func selectionColorsStandOutOnLightAndNightPaper() throws {
        func over(_ color: CGColor, _ base: CGFloat) throws -> CGFloat {
            let c = try #require(color.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent,
                                                 options: nil)?.components)
            let mixed = (0..<3).map { c[$0] * c[3] + base * (1 - c[3]) }
            return 0.2126 * mixed[0] + 0.7152 * mixed[1] + 0.0722 * mixed[2]
        }
        // Night paper and ink as the night transform gives them.
        let nightPaper: CGFloat = 25 / 255, nightInk: CGFloat = 230 / 255
        for emphasized in [true, false] {
            let light = DocumentView.selectionColor(night: false, emphasized: emphasized)
            #expect(try 1 - over(light, 1) >= 0.12, "light paper, emphasized \(emphasized)")
            #expect(try over(light, 1) - over(light, 0) >= 0.5, "black text, emphasized \(emphasized)")
            let night = DocumentView.selectionColor(night: true, emphasized: emphasized)
            #expect(try over(night, nightPaper) - nightPaper >= 0.15, "night paper, emphasized \(emphasized)")
            #expect(try over(night, nightInk) - over(night, nightPaper) >= 0.35, "night text, emphasized \(emphasized)")
        }
        // Whatever highlight color the system has: gray (Graphite), dark, saturated.
        let highlights: [(CGFloat, CGFloat, CGFloat)] = [(0.78, 0.78, 0.78), (0.7, 0.7, 0.7), (0.3, 0.3, 0.3), (0, 0, 0),
                                                         (0, 0, 0.6), (0, 0.5, 0), (1, 0.6, 0.6), (179 / 255, 215 / 255, 1)]
        for (red, green, blue) in highlights {
            let highlight = CGColor(srgbRed: red, green: green, blue: blue, alpha: 1)
            let night = DocumentView.selectionColor(night: true, emphasized: true, highlight: highlight)
            let c = try #require(night.components)
            #expect(try over(night, nightPaper) - nightPaper >= 0.15, "night paper, highlight \(red) \(green) \(blue)")
            #expect((c[0] + c[1] + c[2]) / 3 * c[3] - nightPaper * c[3] > 90.0 / 765, "night paper sum, highlight \(red) \(green) \(blue)")
            #expect(try over(night, nightInk) - over(night, nightPaper) >= 0.35, "night text, highlight \(red) \(green) \(blue)")
        }
        var system = NSColor.selectedTextBackgroundColor
        NSAppearance(named: .aqua)?.performAsCurrentDrawingAppearance {
            system = NSColor.selectedTextBackgroundColor.usingColorSpace(.sRGB) ?? system
        }
        let light = try #require(DocumentView.selectionColor(night: false, emphasized: true).components)
        for (channel, value) in [system.redComponent, system.greenComponent, system.blueComponent].enumerated() {
            #expect(abs(light[channel] * light[3] + 1 - light[3] - value) < 2 / 255, "channel \(channel)")
        }
    }

    // MARK: - Accessibility

    @Test func pagesAndLinksAreAccessibilityElements() async throws {
        let harness = try Harness(Self.sample())
        let view = harness.view
        let content = view.mac.contentView
        #expect(content.accessibilityIdentifier() == "document" && content.accessibilityLabel() == "Document")
        // The prefetch loads the text of the pages on screen ± 1.
        for _ in 0..<100 where view.document?.textIfLoaded(onPage: 1) == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        let elements = try #require(content.accessibilityChildren() as? [PageAccessibilityElement])
        let page1 = try #require(elements.first { $0.accessibilityIdentifier() == "page.1" })
        #expect(page1.accessibilityLabel() == "Page 1")
        let pageText = try await harness.text(onPage: 0)
        #expect((page1.accessibilityValue() as? String) == pageText.string as String)
        #expect(elements.contains { $0.accessibilityIdentifier() == "page.2" })
        #expect(!elements.contains { $0.accessibilityIdentifier() == "page.4" })
        let figures = try #require(elements.first { $0.accessibilityLabel()?.contains("Figures") == true })
        #expect(figures.accessibilityRole() == .link && figures.accessibilityIdentifier()?.hasPrefix("link.1.") == true)

        // Frames follow scrolling, without a rebuild.
        let before = page1.accessibilityFrame()
        #expect(before.width > 0)
        try harness.key(125, NSDownArrowFunctionKey)
        let after = page1.accessibilityFrame()
        #expect(Self.close(after.minY - before.minY, 40, 0.5), "\(before) \(after)")
        #expect(figures.accessibilityPerformPress())
        #expect(view.currentPageIndex > 0)
    }

    // MARK: - The launch cases, drawn

    /// The window's layer tree, drawn at 2× (y down), as RGBA.
    static func snapshot(_ harness: Harness, name: String) throws -> (pixels: [UInt8], width: Int) {
        // Rows come out top first, as in `pageLayersAreTopDownInTheRealHierarchy`.
        CATransaction.flush()
        let root = try #require(harness.window.contentView?.layer)
        let scale = 2
        let width = Int(root.bounds.width) * scale, height = Int(root.bounds.height) * scale
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        harness.window.effectiveAppearance.performAsCurrentDrawingAppearance {
            root.render(in: context)
        }
        let image = try #require(context.makeImage())
        // For looking at: TEST_RUNNER_NIGHTPDF_RENDER_SHOTS=<folder> keeps the
        // PNGs (an unsandboxed test host, ENABLE_APP_SANDBOX=NO, can write there).
        if let path = ProcessInfo.processInfo.environment["NIGHTPDF_RENDER_SHOTS"] {
            let folder = URL(filePath: path)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appending(path: "\(name).png") as CFURL
            let destination = try #require(CGImageDestinationCreateWithURL(url, "public.png" as CFString, 1, nil))
            CGImageDestinationAddImage(destination, image, nil)
            #expect(CGImageDestinationFinalize(destination))
        }
        return (TestPDF.rgba(image), width)
    }

    static func pixel(_ shot: (pixels: [UInt8], width: Int), _ x: CGFloat, _ y: CGFloat) -> (Int, Int, Int) {
        let offset = (Int(y * 2) * shot.width + Int(x * 2)) * 4
        return (Int(shot.pixels[offset]), Int(shot.pixels[offset + 1]), Int(shot.pixels[offset + 2]))
    }

    /// A selection on a dark and on a light page, and pages against the
    /// system appearance:
    /// paper, night paper and canvas where they belong (the canvas between
    /// pages follows the pages, not the system), and the selection standing
    /// out from the paper with the text under it still readable. (The
    /// offscreen window is never key, so the selection has its unemphasized
    /// color.)
    @Test(arguments: ["selection-dark", "selection-light", "continuous-dark-lightSystem", "continuous-light-darkSystem"])
    func launchCasesDrawTheirColors(_ name: String) async throws {
        let parts = name.split(separator: "-")
        let dark = parts[1] == "dark"
        let darkSystem = parts.count > 2 ? parts[2] == "darkSystem" : dark
        let mode: PageLayout = name.hasPrefix("paged") ? .paged : .continuous
        let harness = try Harness(Self.sample(), size: CGSize(width: 820, height: 840), layout: mode) { view in
            view.invertsPages = dark
        }
        harness.window.appearance = NSAppearance(named: darkSystem ? .darkAqua : .aqua)
        harness.layOut()
        let view = harness.view
        if mode == .continuous {
            // Page 2 at the top, under the gap that separates it from page 1.
            view.go(toPage: 1, addsToHistory: false)
        }
        if name.hasPrefix("selection") {
            view.go(toPage: 1, addsToHistory: false)
            _ = try await harness.text(onPage: 1)
            try harness.drag(from: harness.windowPoint(page: 1, CGPoint(x: 150, y: 700)),
                             to: harness.windowPoint(page: 1, CGPoint(x: 300, y: 660)))
            #expect(view.selectedText?.isEmpty == false)
        }
        let page = view.currentPageIndex
        let frame = view.mac.contentView.convert(try #require(view.livePageLayers[page]).frame, to: view)
        let flipped = CGRect(x: frame.minX, y: view.bounds.height - frame.maxY, width: frame.width, height: frame.height)
        let top = view.isFlipped ? frame : flipped
        let shot = try Self.snapshot(harness, name: name)

        let paper = Self.pixel(shot, top.minX + 10, top.midY)
        // Beside the page where there is room, else in the gap or margin above it.
        let canvas = top.minX > 5 ? Self.pixel(shot, top.minX - 3, top.midY) : Self.pixel(shot, top.midX, top.minY - 3)
        if dark {
            #expect(paper.0 < 40 && paper.1 < 40 && paper.2 < 40, "night paper \(paper)")
            #expect(canvas.0 < 10 && canvas.1 < 10 && canvas.2 < 10, "black canvas \(canvas)")
        } else {
            #expect(paper.0 > 245 && paper.1 > 245 && paper.2 > 245, "paper \(paper)")
            #expect(canvas.0 > 225 && canvas.1 > 225 && canvas.2 > 225, "light canvas \(canvas)")
        }
        guard name.hasPrefix("selection") else { return }
        let text = try await harness.text(onPage: 1)
        let quad = try #require(text.quads(for: text.string.range(of: "adipiscing vitae")).first)
        let origin = try harness.viewport.documentPoint(CGPoint(x: quad.bounds.minX, y: quad.bounds.maxY), page: 1)
        let end = try harness.viewport.documentPoint(CGPoint(x: quad.bounds.maxX, y: quad.bounds.minY), page: 1)
        let a = view.mac.contentView.convert(origin, to: view), b = view.mac.contentView.convert(end, to: view)
        let rect = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
        let box = view.isFlipped ? rect : CGRect(x: rect.minX, y: view.bounds.height - rect.maxY,
                                                 width: rect.width, height: rect.height)
        let paperSum = paper.0 + paper.1 + paper.2
        // As drawn in the (never key) window, then in a key window's colors.
        for emphasized in [false, true] {
            let selected: (pixels: [UInt8], width: Int)
            if emphasized {
                let color = DocumentView.selectionColor(night: dark, emphasized: true)
                view.livePageLayers.values.forEach { $0.selection.fillColor = color }
                selected = try Self.snapshot(harness, name: name + "-key")
            } else {
                selected = shot
            }
            var darkest = 765, brightest = 0
            for y in stride(from: box.minY + 1, to: box.maxY - 1, by: 0.5) {
                for x in stride(from: box.minX + 1, to: box.maxX - 1, by: 0.5) {
                    let p = Self.pixel(selected, x, y)
                    darkest = min(darkest, p.0 + p.1 + p.2)
                    brightest = max(brightest, p.0 + p.1 + p.2)
                }
            }
            if dark {
                #expect(darkest > paperSum + 90, "the selection lifts the paper: \(darkest) over \(paperSum)")
                #expect(brightest > darkest + 150, "the text stands out: \(darkest)…\(brightest)")
            } else {
                #expect(brightest < paperSum - 60, "the selection tints the paper: \(brightest) under \(paperSum)")
                #expect(brightest > darkest + 300, "the text stands out: \(darkest)…\(brightest)")
            }
        }
    }

    // MARK: - Printing

    /// Prints the sample to a PDF file: every page, in its own colors (never
    /// night pages).
    @Test func printingWritesEveryPageInItsOwnColors() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "print-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        let info = NSPrintInfo(dictionary: [.jobSavingURL: url])
        info.jobDisposition = .save
        info.paperSize = CGSize(width: 612, height: 792)
        let operation = try #require(MacPrinting.operation(data: try Self.sample(), jobName: "Sample", printInfo: info))
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        #expect(operation.run())

        let printed = try #require(CGPDFDocument(url as CFURL))
        #expect(printed.numberOfPages == 9)
        let page = try #require(printed.page(at: 2))
        let box = page.getBoxRect(.mediaBox)
        let width = Int(box.width), height = Int(box.height)
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.drawPDFPage(page)
        let pixels = TestPDF.rgba(try #require(context.makeImage()))
        // A margin pixel is paper white (a night page would be dark all
        // over), and there is dark text.
        let margin = (height / 2 * width + 40) * 4
        #expect(pixels[margin] > 245 && pixels[margin + 1] > 245 && pixels[margin + 2] > 245)
        let darkPixels = stride(from: 0, to: pixels.count, by: 4).filter { pixels[$0] < 60 && pixels[$0 + 1] < 60 }.count
        #expect(darkPixels > 1000)
    }

    /// A print sheet up in one window doesn't stop Print in another; a
    /// second Print in the same window is ignored.
    @Test func printSheetsArePerWindow() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "print-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        let info = NSPrintInfo(dictionary: [.jobSavingURL: url])
        info.jobDisposition = .save
        // Far off every screen, never shown.
        let windows = (0..<2).map { index in
            let window = NSWindow(contentRect: CGRect(x: -30000 - 1000 * index, y: -30000, width: 600, height: 400),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            return window
        }
        let data = try Self.sample()
        MacPrinting.print(data: data, jobName: "A", window: windows[0], printInfo: info)
        let first = try #require(windows[0].attachedSheet)
        MacPrinting.print(data: data, jobName: "B", window: windows[1], printInfo: info)
        let second = try #require(windows[1].attachedSheet, "the other window prints")
        MacPrinting.print(data: data, jobName: "A again", window: windows[0], printInfo: info)
        #expect(windows[0].attachedSheet === first && windows[0].sheets.count == 1)

        for (window, sheet) in zip(windows, [first, second]) {
            window.endSheet(sheet, returnCode: .cancel)
        }
        for _ in 0..<100 where windows.contains(where: MacPrinting.isPrinting(in:)) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!windows.contains(where: MacPrinting.isPrinting(in:)))
        #expect(!FileManager.default.fileExists(atPath: url.path()), "cancelled, nothing printed")
    }

    static let square = "1 0 0 rg 0 0 100 100 re f"

    @Test func pagesWithAnnotationsPrintFromHayro() throws {
        let annotated = TestPDF.make(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Annots [4 0 R] >>",
            "<< /Type /Annot /Subtype /Square /Rect [50 50 150 150] /F 4 /AP << /N 5 0 R >> >>",
            "<< /Type /XObject /Subtype /Form /BBox [0 0 100 100] /Length \(Self.square.utf8.count) >>\nstream\n\(Self.square)\nendstream",
        ])
        let pdf = try #require(CGDataProvider(data: annotated as CFData).flatMap(CGPDFDocument.init))
        let annotatedPage = try #require(pdf.page(at: 1))
        #expect(PrintPagesView.hasAnnotations(annotatedPage))
        let sample = try #require(CGDataProvider(data: try Self.sample() as CFData).flatMap(CGPDFDocument.init))
        let samplePage = try #require(sample.page(at: 1))
        #expect(!PrintPagesView.hasAnnotations(samplePage), "links only")
        // Only annotations with the Print flag print; Hidden ones never do.
        for (flags, prints) in [(0, false), (2 | 4, false), (32, false), (32 | 4, true)] {
            let data = TestPDF.make(objects: [
                "<< /Type /Catalog /Pages 2 0 R >>",
                "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
                "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Annots [4 0 R] >>",
                "<< /Type /Annot /Subtype /Square /Rect [50 50 150 150] /F \(flags) >>",
            ])
            let page = try #require(CGDataProvider(data: data as CFData).flatMap(CGPDFDocument.init)?.page(at: 1))
            #expect(PrintPagesView.hasAnnotations(page) == prints, "/F \(flags)")
        }

        let url = FileManager.default.temporaryDirectory.appending(path: "print-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        let info = NSPrintInfo(dictionary: [.jobSavingURL: url])
        info.jobDisposition = .save
        info.paperSize = CGSize(width: 612, height: 792)
        let operation = try #require(MacPrinting.operation(data: annotated, jobName: "Annotated", printInfo: info))
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        #expect(operation.run())
        let printedDocument = try #require(CGPDFDocument(url as CFURL))
        let printed = try #require(printedDocument.page(at: 1))
        let context = try #require(CGContext(data: nil, width: 612, height: 792, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 612, height: 792))
        context.drawPDFPage(printed)
        let pixels = TestPDF.rgba(try #require(context.makeImage()))
        let centre = (396 * 612 + 306) * 4
        #expect(pixels[centre] > 200 && pixels[centre + 1] < 60 && pixels[centre + 2] < 60, "the square, in red")
    }
}
#endif
