//
//  MemoryTests+iOS.swift
//  NightPdfTests
//

#if os(iOS)
import Testing
import UIKit
@testable import NightPdf

/// The iOS document view's memory over a long document, in a real window of
/// the test host: scrolling end to end with flings, zooming to the maximum
/// and back, two-up, paging, a memory warning and closing.
///
/// Budgets: `MemoryBudget` for the screen's pixels, in bytes of footprint
/// above the host's before the document opened.
@MainActor @Suite(.serialized, .timeLimit(.minutes(10)), .memoryTests)
struct IOSMemoryTests {
    @MainActor final class Host {
        let window: UIWindow
        let controller = UIViewController()
        let view: DocumentView

        init(_ data: Data, layout: PageLayout = .continuous) throws {
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            window = UIWindow(windowScene: scene)
            window.rootViewController = controller
            view = DocumentView(frame: .zero)
            view.document = try HayroDocument(data: data)
            view.layoutMode = layout
            window.isHidden = false
            controller.view.addSubview(view)
            view.frame = controller.view.bounds
            controller.view.layoutIfNeeded()
            view.layoutIfNeeded()
        }

        var scrollView: ZoomingScrollView { view.activeScrollView! }

        var maxY: CGFloat {
            max(scrollView.contentSize.height + scrollView.adjustedContentInset.bottom - scrollView.bounds.height, 0)
        }

        func frames(_ seconds: Double) async {
            try? await Task.sleep(for: .seconds(seconds))
        }

        /// Scrolls to `y` (content offset) at `step` points a frame.
        func scroll(to y: CGFloat, step: CGFloat) async {
            let target = min(max(y, 0), maxY)
            while abs(scrollView.contentOffset.y - target) > 0.5 {
                let offset = scrollView.contentOffset
                let dy = target - offset.y
                scrollView.contentOffset = CGPoint(x: offset.x, y: offset.y + (abs(dy) <= step ? dy : step * (dy > 0 ? 1 : -1)))
                await frames(1.0 / 60)
                if scrollView.contentOffset == offset { break }
            }
        }

        /// A fling: `speed` points a frame, decaying by 3 % a frame.
        func fling(speed: CGFloat, down: Bool) async {
            var speed = speed
            while speed > 1 {
                let offset = scrollView.contentOffset
                let y = min(max(offset.y + (down ? speed : -speed), 0), maxY)
                scrollView.contentOffset = CGPoint(x: offset.x, y: y)
                await frames(1.0 / 60)
                speed *= 0.97
            }
        }

        func close() {
            view.document = nil
            view.removeFromSuperview()
            window.isHidden = true
        }
    }

    static let pages = 600
    static let document = TestPDF.long(pages: pages)

    static var budget: MemoryBudget {
        let scene = UIApplication.shared.connectedScenes.lazy.compactMap { $0 as? UIWindowScene }.first
        guard let screen = scene?.screen else { return MemoryBudget(width: 0, height: 0) }
        return MemoryBudget(width: screen.bounds.width * screen.scale, height: screen.bounds.height * screen.scale)
    }

    static func settledBase() async -> Int {
        _ = document
        HayroDocument.trimAllWorkers()
        try? await Task.sleep(for: .seconds(0.3))
        return Footprint.relieved
    }

    func run(_ name: String, layout: PageLayout = .continuous,
             body: (Host, (String) -> (now: Int, peak: Int)) async throws -> Void) async throws {
        let log = MemoryLog(name: "ios \(UIDevice.current.userInterfaceIdiom == .pad ? "pad" : "phone") \(name)")
        let sampler = FootprintPeak()
        defer { sampler.stop() }
        let base = await Self.settledBase()
        let drawnBefore = TiledPageLayer.allDrawn.withLock { $0 }
        _ = sampler.take()
        var host: Host? = try Host(Self.document, layout: layout)
        await host?.frames(1.5)
        let reading: (String) -> (now: Int, peak: Int) = { label in
            let peak = sampler.take() - base, now = Footprint.current - base
            log.note(label, now: now, peak: peak)
            return (now, peak)
        }
        let open = reading("open")
        #expect(open.peak <= Self.budget.idle, "open: \(Footprint.megabytes(open.peak)) MB over \(Footprint.megabytes(Self.budget.idle))")
        try await body(host!, reading)

        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: UIApplication.shared)
        MemoryPressure.shared.handleMemoryPressure()
        await host?.frames(1)
        let warned = reading("after memory warning")
        #expect(warned.now <= Self.budget.idle,
                "after warning: \(Footprint.megabytes(warned.now)) MB over \(Footprint.megabytes(Self.budget.idle))")

        let drawn = TiledPageLayer.allDrawn.withLock { $0 }
        // Every tile but the odd unaligned edge is rendered straight into
        // Core Animation's bitmap, not through an image.
        #expect(drawn.tiles > drawnBefore.tiles
                && drawn.inPlace - drawnBefore.inPlace >= (drawn.tiles - drawnBefore.tiles) * 9 / 10,
                "\(drawn.inPlace - drawnBefore.inPlace) of \(drawn.tiles - drawnBefore.tiles) tiles in place")
        host?.close()
        host = nil
        try? await Task.sleep(for: .seconds(0.5))
        HayroDocument.trimAllWorkers()
        try? await Task.sleep(for: .seconds(0.5))
        malloc_zone_pressure_relief(nil, 0)
        let closed = reading("closed")
        #expect(closed.now <= MemoryBudget.closed, "closed: \(Footprint.megabytes(closed.now)) MB left behind")
    }

    @Test func scrollEndToEnd() async throws {
        try await run("scroll") { host, reading in
            var settled: [Int] = []
            for pass in 1...3 {
                let screen = host.scrollView.bounds.height
                await host.scroll(to: host.maxY, step: screen * 1.5)
                await host.fling(speed: screen * 0.5, down: false)
                await host.scroll(to: 0, step: screen * 1.5)
                await host.fling(speed: screen * 0.5, down: true)
                await host.frames(1)
                let pass = reading("pass \(pass)")
                #expect(pass.peak <= Self.budget.scrolling,
                        "scroll peak \(Footprint.megabytes(pass.peak)) MB over \(Footprint.megabytes(Self.budget.scrolling))")
                #expect(pass.now <= Self.budget.settled,
                        "scrolled: \(Footprint.megabytes(pass.now)) MB over \(Footprint.megabytes(Self.budget.settled))")
                settled.append(pass.now)
            }
            // What the pages hold varies within the tile limits from one
            // pass to the next; growth would leave the last above them all.
            #expect(settled[2] <= settled[..<2].max()! + MemoryBudget.growth,
                    "pass 3 at \(Footprint.megabytes(settled[2])) MB, above passes 1–2 (\(settled.map(Footprint.megabytes)))")
        }
    }

    @Test func zoomCycles() async throws {
        try await run("zoom") { host, reading in
            await host.scroll(to: host.maxY * 0.3, step: host.scrollView.bounds.height)
            await host.frames(0.5)
            var settled: [Int] = []
            for cycle in 1...4 {
                for _ in 0..<12 {
                    host.view.zoomIn()
                    await host.frames(0.4)
                }
                for step in 0..<16 {
                    let offset = host.scrollView.contentOffset
                    let pan = host.scrollView.bounds.width * 0.4 * (step % 8 < 4 ? 1 : -1)
                    host.scrollView.contentOffset = host.scrollView.clampedOffset(
                        CGPoint(x: offset.x + pan, y: offset.y + host.scrollView.bounds.height * 0.3))
                    await host.frames(0.15)
                }
                for _ in 0..<12 {
                    host.view.zoomOut()
                    await host.frames(0.4)
                }
                host.view.zoomToFit()
                await host.frames(1)
                let cycle = reading("cycle \(cycle)")
                #expect(cycle.peak <= Self.budget.zooming,
                        "zoom peak \(Footprint.megabytes(cycle.peak)) MB over \(Footprint.megabytes(Self.budget.zooming))")
                settled.append(cycle.now)
            }
            // What the pages hold varies within the tile limits from one
            // cycle to the next; growth would leave the last above them all.
            #expect(settled[3] <= settled[..<3].max()! + MemoryBudget.growth,
                    "cycle 4 at \(Footprint.megabytes(settled[3])) MB, above cycles 1–3 (\(settled.map(Footprint.megabytes)))")
        }
    }

    @Test func twoUp() async throws {
        try await run("two-up", layout: .twoUp) { host, reading in
            let screen = host.scrollView.bounds.height
            await host.scroll(to: host.maxY, step: screen * 1.5)
            await host.scroll(to: 0, step: screen * 1.5)
            await host.frames(1)
            let end = reading("scrolled")
            #expect(end.peak <= Self.budget.moving,
                    "two-up peak \(Footprint.megabytes(end.peak)) MB over \(Footprint.megabytes(Self.budget.moving))")
            #expect(end.now <= Self.budget.settled)
        }
    }

    @Test func pagedHundredPages() async throws {
        try await run("paged", layout: .paged) { host, reading in
            for _ in 0..<100 {
                host.view.step(forward: true)
                await host.frames(0.1)
            }
            await host.frames(1)
            let end = reading("100 pages")
            #expect(end.peak <= Self.budget.moving)
            #expect(end.now <= Self.budget.settled)
        }
    }

    @Test func reopenTenTimes() async throws {
        let log = MemoryLog(name: "ios reopen")
        let base = await Self.settledBase()
        var after: [Int] = []
        for round in 0..<10 {
            let host = try Host(Self.document)
            await host.frames(0.6)
            await host.scroll(to: host.maxY * 0.05, step: host.scrollView.bounds.height)
            await host.frames(0.3)
            host.close()
            await host.frames(0.3)
            HayroDocument.trimAllWorkers()
            await host.frames(0.3)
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
