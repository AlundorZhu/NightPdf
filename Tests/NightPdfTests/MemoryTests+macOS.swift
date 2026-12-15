//
//  MemoryTests+macOS.swift
//  NightPdfTests
//

#if os(macOS)
import AppKit
import Metal
import QuartzCore
import Testing
@testable import NightPdf

/// The Mac document view's memory over a long document: scrolling end to end,
/// zooming to the maximum and back, two-up, paging, Select All, a memory
/// warning and closing. Core Animation draws the window offscreen through a
/// `CARenderer`, which asks for tiles as a screen does, so the tests run on a
/// locked or headless Mac too.
///
/// Windows are 1× (`backingScale` 1) at twice the point size of the Retina
/// window they stand for: the same pixels, so the same tiles.
///
/// Budgets: `MemoryBudget` for the window's pixels, in bytes of footprint
/// above the host's before the document opened.
@MainActor @Suite(.serialized, .timeLimit(.minutes(10)), .memoryTests)
struct MacMemoryTests {
    nonisolated struct Window: Sendable {
        let name: String
        let size: CGSize

        /// 1440 × 900 at 2× (a default window on a 14" MacBook Pro).
        static let standard = Window(name: "1440x900@2x", size: CGSize(width: 2880, height: 1800))
        /// 3008 × 1692 at 2× (full screen on a 6K display).
        static let large = Window(name: "3008x1692@2x", size: CGSize(width: 6016, height: 3384))

        var budget: MemoryBudget { MemoryBudget(width: size.width, height: size.height) }
    }

    /// A document view whose pages a `CARenderer` draws into a Metal texture,
    /// as a screen would: the window server draws nothing while the screen is
    /// locked, and a view outside a window has no layer tree above its own,
    /// so the renderer gets the pages' container, moved and scaled each frame
    /// as the clip view shows it.
    @MainActor final class Screen {
        let view: DocumentView
        let renderer: CARenderer
        private let root = CALayer()
        private let texture: MTLTexture
        /// Over this footprint the test stops scrolling and zooming, so a
        /// runaway fails the test instead of filling the Mac's memory.
        var limit = Int.max
        private(set) var isOverLimit = false

        init(_ data: Data, size: CGSize, layout: PageLayout = .continuous) throws {
            view = DocumentView(frame: CGRect(origin: .zero, size: size))
            view.mac.backingScale = 1
            view.document = try HayroDocument(data: data)
            view.layoutMode = layout
            let device = try #require(MTLCreateSystemDefaultDevice())
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: Int(size.width),
                                                                      height: Int(size.height), mipmapped: false)
            descriptor.usage = [.renderTarget, .shaderRead]
            descriptor.storageMode = Self.shots == nil ? .private : .shared
            texture = try #require(device.makeTexture(descriptor: descriptor))
            renderer = CARenderer(mtlTexture: texture, options: nil)
            root.frame = CGRect(origin: .zero, size: size)
            root.backgroundColor = CGColor(gray: 0, alpha: 1)
            root.addSublayer(try #require(view.mac.contentView.layer))
            renderer.layer = root
            renderer.bounds = root.bounds
            layOut()
        }

        func resize(_ size: CGSize) {
            view.setFrameSize(size)
            root.frame = CGRect(origin: .zero, size: size)
            renderer.bounds = root.bounds
            layOut()
            view.commitRenderBase()
        }

        func layOut() {
            view.mac.scrollView.needsLayout = true
            view.layoutSubtreeIfNeeded()
        }

        /// One frame: lay out, commit, render, and give the tile threads a
        /// sixtieth of a second.
        func frame() async {
            view.layoutSubtreeIfNeeded()
            // The container is flipped: its top sits at the root's top, less
            // what is scrolled past.
            let zoom = view.mac.scrollView.magnification, origin = clip.bounds.origin
            let content = view.mac.contentView
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            content.layer?.anchorPoint = .zero
            content.layer?.transform = CATransform3DMakeScale(zoom, zoom, 1)
            content.layer?.position = CGPoint(x: -origin.x * zoom,
                                              y: root.bounds.height - (content.bounds.height - origin.y) * zoom)
            CATransaction.commit()
            CATransaction.flush()
            renderer.beginFrame(atTime: CACurrentMediaTime(), timeStamp: nil)
            renderer.addUpdate(renderer.bounds)
            renderer.render()
            renderer.endFrame()
            try? await Task.sleep(for: .seconds(1.0 / 60))
            if !isOverLimit, Footprint.current > limit {
                isOverLimit = true
                let layers = view.livePageLayers.values
                let tiles = Footprint.megabytes(layers.reduce(0) { $0 + $1.tileBytes })
                let refreshing = layers.filter(\.isRefreshingTiles).count
                let usable = view.platformViewport()?.isUsable ?? false
                let message = "over \(Footprint.megabytes(limit)) MB: \(layers.count) page layers holding \(tiles) MB "
                    + "of tiles, \(refreshing) refreshing, viewport usable \(usable)"
                Issue.record(Comment(rawValue: message))
            }
        }

        /// TEST_RUNNER_NIGHTPDF_MEMSHOTS=<dir> keeps PNGs of the screen at a
        /// few steps (blank pages, blurry text).
        static let shots = ProcessInfo.processInfo.environment["NIGHTPDF_MEMSHOTS"].flatMap { $0.isEmpty ? nil : $0 }

        /// The next frame, as `name`.png in the shots directory.
        func shot(_ name: String) async {
            await frame()
            guard let shots = Self.shots else { return }
            try? await Task.sleep(for: .seconds(0.1))   // the GPU finishing the frame
            let width = texture.width, height = texture.height
            var pixels = Data(count: width * height * 4)
            pixels.withUnsafeMutableBytes {
                texture.getBytes($0.baseAddress!, bytesPerRow: width * 4,
                                 from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            }
            guard let provider = CGDataProvider(data: pixels as CFData),
                  let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                      bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue
                                                               | CGBitmapInfo.byteOrder32Little.rawValue),
                                      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
            else { return }
            // The renderer's rows run bottom up.
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                              | CGBitmapInfo.byteOrder32Little.rawValue)
            else { return }
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let upright = context.makeImage() else { return }
            let png = NSBitmapImageRep(cgImage: upright).representation(using: .png, properties: [:])
            try? png?.write(to: URL(fileURLWithPath: shots).appendingPathComponent(name + ".png"))
        }

        func frames(_ seconds: Double) async {
            let end = Date(timeIntervalSinceNow: seconds)
            while Date() < end, !isOverLimit { await frame() }
        }

        var clip: NSClipView { view.mac.clipView }
        var maxY: CGFloat { max(view.mac.contentView.frame.height - clip.bounds.height, 0) }

        /// Scrolls to `y` at `step` document points a frame.
        func scroll(to y: CGFloat, step: CGFloat) async {
            let target = min(max(y, 0), maxY)
            while abs(clip.bounds.origin.y - target) > 0.5 {
                let origin = clip.bounds.origin
                let dy = target - origin.y
                view.platformScroll(to: CGPoint(x: origin.x, y: origin.y + (abs(dy) <= step ? dy : step * (dy > 0 ? 1 : -1))),
                                    animated: false)
                await frame()
                if isOverLimit { return }
                if clip.bounds.origin == origin { break }
            }
        }

        /// A fling: `speed` points a frame, decaying by 3 % a frame.
        func fling(speed: CGFloat, down: Bool) async {
            var speed = speed
            while speed > 1 {
                let origin = clip.bounds.origin
                view.platformScroll(to: CGPoint(x: origin.x, y: origin.y + (down ? speed : -speed)), animated: false)
                await frame()
                if isOverLimit { return }
                speed *= 0.97
            }
        }

        func close() {
            renderer.layer = nil
            view.mac.contentView.layer?.removeFromSuperlayer()
            view.document = nil
        }
    }

    static let pages = 600
    static let document = TestPDF.long(pages: pages)

    /// The footprint before a test opens anything, once the same window has
    /// shown the document and closed: what the allocator keeps of that (and
    /// of the test before, which it may give back at any time) is in the
    /// base, not in the readings.
    static func settledBase(_ window: Window, layout: PageLayout = .continuous) async throws -> Int {
        try await warmUp(window, layout: layout)
        try? await Task.sleep(for: .seconds(1))
        HayroDocument.trimAllWorkers()
        try? await Task.sleep(for: .seconds(0.3))
        return Footprint.relieved
    }

    private static func warmUp(_ window: Window, layout: PageLayout) async throws {
        let screen = try Screen(document, size: window.size, layout: layout)
        await screen.frames(1)
        MemoryPressure.shared.handleMemoryPressure()
        await screen.frames(1)
        screen.close()
    }

    func run(_ name: String, _ window: Window, layout: PageLayout = .continuous,
             body: (Screen, (String) -> (now: Int, peak: Int)) async throws -> Void) async throws {
        let log = MemoryLog(name: "mac \(window.name) \(name)")
        let sampler = FootprintPeak()
        defer { sampler.stop() }
        let base = try await Self.settledBase(window, layout: layout)
        let drawnBefore = TiledPageLayer.allDrawn.withLock { $0 }
        _ = sampler.take()
        var screen: Screen? = try Screen(Self.document, size: window.size, layout: layout)
        screen?.limit = base + 2 * window.budget.zooming
        await screen?.frames(1.5)
        let reading: (String) -> (now: Int, peak: Int) = { label in
            let peak = sampler.take() - base, now = Footprint.current - base
            log.note(label, now: now, peak: peak)
            return (now, peak)
        }
        let open = reading("open")
        #expect(open.peak <= window.budget.idle, "open: \(Footprint.megabytes(open.peak)) MB over \(Footprint.megabytes(window.budget.idle))")
        try await body(screen!, reading)

        // A memory warning gives back everything but the screen.
        MemoryPressure.shared.handleMemoryPressure()
        await screen?.frames(1)
        let warned = reading("after memory warning")
        // TEST_RUNNER_NIGHTPDF_MEMHOLD=<seconds> keeps the document open here,
        // for heap, vmmap and footprint (with TEST_RUNNER_MallocStackLogging=lite).
        if let hold = ProcessInfo.processInfo.environment["NIGHTPDF_MEMHOLD"].flatMap(Double.init) {
            await screen?.frames(hold)
        }
        #expect(warned.now <= window.budget.idle,
                "after warning: \(Footprint.megabytes(warned.now)) MB over \(Footprint.megabytes(window.budget.idle))")

        let drawn = TiledPageLayer.allDrawn.withLock { $0 }
        // Every tile but the odd unaligned edge is rendered straight into
        // Core Animation's bitmap, not through an image.
        #expect(drawn.tiles > drawnBefore.tiles
                && drawn.inPlace - drawnBefore.inPlace >= (drawn.tiles - drawnBefore.tiles) * 9 / 10,
                "\(drawn.inPlace - drawnBefore.inPlace) of \(drawn.tiles - drawnBefore.tiles) tiles in place")
        screen?.close()
        screen = nil
        try? await Task.sleep(for: .seconds(0.5))
        HayroDocument.trimAllWorkers()
        try? await Task.sleep(for: .seconds(0.5))
        malloc_zone_pressure_relief(nil, 0)
        let closed = reading("closed")
        #expect(closed.now <= MemoryBudget.closed, "closed: \(Footprint.megabytes(closed.now)) MB left behind")
    }

    @Test(arguments: [Window.standard, Window.large])
    func scrollEndToEnd(_ window: Window) async throws {
        try await run("scroll", window) { screen, reading in
            var settled: [Int] = []
            for pass in 1...3 {
                await screen.scroll(to: screen.maxY, step: screen.clip.bounds.height * 1.5)
                await screen.fling(speed: screen.clip.bounds.height * 0.5, down: false)
                if pass == 1 {
                    await screen.shot("scroll \(window.name) flung")
                    await screen.frames(0.3)
                    await screen.shot("scroll \(window.name) flung 0.3 s")
                }
                await screen.scroll(to: 0, step: screen.clip.bounds.height * 1.5)
                await screen.fling(speed: screen.clip.bounds.height * 0.5, down: true)
                await screen.frames(1)
                let pass = reading("pass \(pass)")
                #expect(pass.peak <= window.budget.scrolling,
                        "scroll peak \(Footprint.megabytes(pass.peak)) MB over \(Footprint.megabytes(window.budget.scrolling))")
                #expect(pass.now <= window.budget.settled,
                        "scrolled: \(Footprint.megabytes(pass.now)) MB over \(Footprint.megabytes(window.budget.settled))")
                settled.append(pass.now)
            }
            // What the pages hold varies within the tile limits from one
            // pass to the next; growth would leave the last above them all.
            #expect(settled[2] <= settled[..<2].max()! + MemoryBudget.growth,
                    "pass 3 at \(Footprint.megabytes(settled[2])) MB, above passes 1–2 (\(settled.map(Footprint.megabytes)))")
        }
    }

    @Test(arguments: [Window.standard, Window.large])
    func zoomCycles(_ window: Window) async throws {
        try await run("zoom", window) { screen, reading in
            await screen.scroll(to: screen.maxY * 0.3, step: screen.clip.bounds.height)
            await screen.frames(0.5)
            var settled: [Int] = []
            for cycle in 1...4 {
                var peaks: [Int] = []
                for _ in 0..<12 {
                    screen.view.zoomIn()
                    await screen.frames(0.25)
                }
                if cycle == 1 { await screen.shot("zoom \(window.name) top") }
                peaks.append(reading("cycle \(cycle) zoomed in").peak)
                for step in 0..<16 {
                    let origin = screen.clip.bounds.origin
                    let pan = screen.clip.bounds.width * 0.4 * (step % 8 < 4 ? 1 : -1)
                    screen.view.platformScroll(to: CGPoint(x: origin.x + pan, y: origin.y + screen.clip.bounds.height * 0.3),
                                               animated: false)
                    await screen.frames(0.15)
                }
                if cycle == 1 { await screen.shot("zoom \(window.name) panned") }
                peaks.append(reading("cycle \(cycle) panned").peak)
                for _ in 0..<24 {
                    screen.view.zoomOut()
                    await screen.frames(0.15)
                }
                peaks.append(reading("cycle \(cycle) zoomed out").peak)
                screen.view.zoomToFit()
                await screen.frames(1)
                if cycle == 1 { await screen.shot("zoom \(window.name) fit") }
                let cycle = reading("cycle \(cycle)")
                let peak = max(cycle.peak, peaks.max()!)
                #expect(peak <= window.budget.zooming,
                        "zoom peak \(Footprint.megabytes(peak)) MB over \(Footprint.megabytes(window.budget.zooming))")
                settled.append(cycle.now)
            }
            // What the pages hold varies within the tile limits from one
            // cycle to the next; growth would leave the last above them all.
            #expect(settled[3] <= settled[..<3].max()! + MemoryBudget.growth,
                    "cycle 4 at \(Footprint.megabytes(settled[3])) MB, above cycles 1–3 (\(settled.map(Footprint.megabytes)))")
        }
    }

    @Test(arguments: [Window.standard, Window.large])
    func twoUp(_ window: Window) async throws {
        try await run("two-up", window, layout: .twoUp) { screen, reading in
            await screen.scroll(to: screen.maxY, step: screen.clip.bounds.height * 1.5)
            await screen.scroll(to: 0, step: screen.clip.bounds.height * 1.5)
            await screen.frames(1)
            let end = reading("scrolled")
            #expect(end.peak <= window.budget.moving,
                    "two-up peak \(Footprint.megabytes(end.peak)) MB over \(Footprint.megabytes(window.budget.moving))")
            #expect(end.now <= window.budget.settled)
        }
    }

    @Test func pageByPage() async throws {
        try await run("pages", .standard) { screen, reading in
            for _ in 0..<100 {
                screen.view.keyPage(forward: true)
                await screen.frames(0.1)
            }
            await screen.frames(1)
            let end = reading("100 pages")
            #expect(end.peak <= Window.standard.budget.moving)
            #expect(end.now <= Window.standard.budget.settled)
        }
    }

    @Test func selectAllAndScroll() async throws {
        try await run("select all", .standard) { screen, reading in
            screen.view.selectAllText()
            await screen.frames(1)
            screen.view.copySelection()
            await screen.scroll(to: screen.maxY * 0.2, step: screen.clip.bounds.height * 1.5)
            await screen.frames(1)
            let selected = reading("selected and scrolled")
            #expect(selected.peak <= Window.standard.budget.moving)
            screen.view.clearSelection()
        }
    }

    @Test func resizeRepeatedly() async throws {
        try await run("resize", .standard) { screen, reading in
            for step in 0..<20 {
                screen.resize(step % 2 == 0 ? CGSize(width: 2400, height: 1500) : Window.standard.size)
                await screen.frames(0.3)
            }
            screen.resize(Window.standard.size)
            await screen.frames(1)
            let end = reading("resized 20 times")
            #expect(end.peak <= Window.standard.budget.moving)
        }
    }

    @Test func reopenTenTimes() async throws {
        let log = MemoryLog(name: "mac reopen")
        let base = try await Self.settledBase(.standard)
        var after: [Int] = []
        for round in 0..<10 {
            let screen = try Screen(Self.document, size: Window.standard.size)
            await screen.frames(0.6)
            await screen.scroll(to: screen.maxY * 0.05, step: screen.clip.bounds.height)
            await screen.frames(0.3)
            screen.close()
            try? await Task.sleep(for: .seconds(0.3))
            HayroDocument.trimAllWorkers()
            try? await Task.sleep(for: .seconds(0.3))
            after.append(Footprint.current - base)
            log.note("closed \(round)", now: after.last!, peak: after.last!)
        }
        #expect(after[9] - after[1] <= 8 << 20, "each open and close leaks: \(after.map(Footprint.megabytes))")
        let closed = Footprint.relieved - base
        log.note("closed, relieved", now: closed, peak: closed)
        #expect(closed <= MemoryBudget.closed, "closed: \(Footprint.megabytes(closed)) MB left behind")
    }
}
#endif
