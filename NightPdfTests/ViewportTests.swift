//
//  ViewportTests.swift
//  NightPdfTests
//

import CoreGraphics
import Testing
@testable import NightPdf

/// The scroll geometry both platforms share: jumps and the saved reading spot
/// must be exact inverses on any layout, zoom, inset and page rotation.
@Suite(.timeLimit(.minutes(1)))
nonisolated struct ViewportTests {
    static let rotations = [0, 90, 180, 270]
    static let iPhone = CGSize(width: 393, height: 852)

    /// Twelve pages: every rotation, letter-sized or with a small offset crop box.
    static let pages: [PageGeometry] = (0..<12).map { index in
        let crop = index % 3 == 1 ? CGRect(x: 50, y: 100, width: 350, height: 500)
                                  : CGRect(x: 0, y: 0, width: 612, height: 792)
        return PageGeometry(cropBox: crop, rotation: rotations[index % 4])
    }

    static func viewport(_ mode: DocumentLayout.Mode, pages: [PageGeometry] = pages, zoom: CGFloat,
                         top: CGFloat = 0, bottom: CGFloat = 0, size: CGSize = iPhone,
                         origin: CGPoint? = nil) -> Viewport {
        let layout = DocumentLayout(pageSizes: pages.map(\.size), mode: mode)
        var viewport = Viewport(layout: layout, pages: pages, zoom: zoom, origin: .zero, size: size,
                                insets: (top, 0, bottom, 0))
        viewport.origin = viewport.clamped(origin ?? CGPoint(x: 0, y: -.greatestFiniteMagnitude))
        return viewport
    }

    /// Destinations on `page` without a point, with one coordinate, and with
    /// both, all from one spot on the page as shown.
    static func destinations(page: Int, geometry: PageGeometry) -> [PageDestination] {
        let user = CGPoint(x: 40, y: 300).applying(geometry.fromDisplay)
        return [PageDestination(pageIndex: page),
                PageDestination(pageIndex: page, left: user.x),
                PageDestination(pageIndex: page, top: user.y),
                PageDestination(pageIndex: page, left: user.x, top: user.y)]
    }

    @Test func readingDestinationIsTheExactInverseOfAJump() {
        var cases = 0
        var failures: [String] = []
        for mode in [DocumentLayout.Mode.continuous, .twoUp, .single] {
            // `.single` holds one page: try each page (so each rotation) on its own.
            let documents = mode == .single ? Self.pages.map { [$0] } : [Self.pages]
            for pages in documents {
                for zoom in [0.5, 0.64, 1, 2.5, 8] as [CGFloat] {
                    for top in [0, 59, 120] as [CGFloat] {
                        let start = Self.viewport(mode, pages: pages, zoom: zoom, top: top, bottom: 40)
                        for page in pages.indices {
                            for destination in Self.destinations(page: page, geometry: pages[page]) {
                                cases += 1
                                guard let jumped = start.origin(for: destination) else {
                                    failures.append("no origin for \(destination) \(mode) \(zoom) \(top)")
                                    continue
                                }
                                var there = start
                                there.origin = jumped
                                guard let reading = there.readingDestination(),
                                      let back = there.origin(for: reading) else {
                                    failures.append("no reading destination at \(jumped) \(mode) \(zoom) \(top)")
                                    continue
                                }
                                let error = hypot(back.x - jumped.x, back.y - jumped.y) * zoom
                                if error >= 0.5 {
                                    failures.append("\(mode) zoom \(zoom) top \(top) \(destination): \(jumped) → \(reading) → \(back)")
                                }
                            }
                        }
                    }
                }
            }
        }
        #expect(cases == 3 * 5 * 3 * 12 * 4)
        #expect(failures.isEmpty, "\(failures.count) failures, first: \(failures.prefix(3))")
    }

    @Test(arguments: rotations)
    func pageTopJumpPutsTheShownTopOnTheReadingLine(rotation: Int) throws {
        // Pages 4 to 7 sit mid-document, where nothing is clamped.
        let page = try #require((4...7).first { Self.pages[$0].rotation == rotation })
        for zoom in [0.64, 1, 2.5] as [CGFloat] {
            var viewport = Self.viewport(.continuous, zoom: zoom, top: 59)
            viewport.origin = try #require(viewport.origin(for: PageDestination(pageIndex: page)))
            #expect(abs(viewport.readingLine - viewport.layout.frames[page].minY) < 1e-6)
        }
    }

    /// A destination with one coordinate keeps the other at the page's
    /// top-left as shown: the coordinate that sets the shown height (y for
    /// 0° and 180°, x for 90° and 270°) lands on the reading line; the other
    /// one alone means the page top.
    @Test(arguments: rotations)
    func oneCoordinateDestinationsFollowThePageAsShown(rotation: Int) throws {
        let page = try #require((4...7).first { Self.pages[$0].rotation == rotation })
        let geometry = Self.pages[page]
        let user = CGPoint(x: 50, y: 200).applying(geometry.fromDisplay)
        let upright = rotation % 180 == 0
        let setsHeight = upright ? PageDestination(pageIndex: page, top: user.y)
                                 : PageDestination(pageIndex: page, left: user.x)
        let other = upright ? PageDestination(pageIndex: page, left: user.x)
                            : PageDestination(pageIndex: page, top: user.y)
        var viewport = Self.viewport(.continuous, zoom: 1, top: 59)
        viewport.origin = try #require(viewport.origin(for: setsHeight))
        #expect(abs(viewport.readingLine - (viewport.layout.frames[page].minY + 200)) < 1e-6)
        viewport.origin = try #require(viewport.origin(for: other))
        #expect(abs(viewport.readingLine - viewport.layout.frames[page].minY) < 1e-6)
    }

    @Test func jumpsClampAtBothEnds() throws {
        let viewport = Self.viewport(.continuous, zoom: 1, top: 59, bottom: 40)
        let first = try #require(viewport.origin(for: PageDestination(pageIndex: 0)))
        #expect(first.y == -59)
        let last = Self.pages.count - 1
        let bottom = CGPoint(x: 0, y: Self.pages[last].size.height).applying(Self.pages[last].fromDisplay)
        let end = try #require(viewport.origin(for: PageDestination(pageIndex: last, left: bottom.x, top: bottom.y)))
        #expect(abs(end.y - (viewport.layout.size.height - 852 + 40)) < 1e-9)
        #expect(viewport.clamped(CGPoint(x: 0, y: -1000)).y == -59)
        #expect(viewport.clamped(CGPoint(x: 0, y: 1e9)).y == end.y)
    }

    @Test func clampingCentresANarrowDocument() {
        // Mac zoomed out: the document is narrower than the view.
        let viewport = Self.viewport(.continuous, zoom: 0.25, size: CGSize(width: 800, height: 600))
        let width = viewport.layout.size.width   // the widest page as shown: 792
        let x = viewport.clamped(CGPoint(x: 500, y: 0)).x
        #expect(abs((-x * 0.25) - (800 - width * 0.25) / 2) < 1e-9)
        // At the fit, the document fills the width exactly.
        let fit = Self.viewport(.continuous, zoom: 393 / width)
        #expect(abs(fit.clamped(CGPoint(x: 30, y: 0)).x) < 1e-9)
    }

    @Test func jumpsKeepXWhenThePageIsInViewAndMoveItWhenNot() throws {
        // Continuous, zoomed in and scrolled right: every page is in view
        // horizontally, so x stays.
        let continuous = Self.viewport(.continuous, zoom: 2.5, origin: CGPoint(x: 300, y: 0))
        #expect(continuous.origin.x == 300)
        #expect(try #require(continuous.origin(for: PageDestination(pageIndex: 6))).x == 300)

        // Two-up, zoomed in on the left column: a right-hand page is off to
        // the side, so the view moves to its left edge.
        let twoUp = Self.viewport(.twoUp, zoom: 2.5, origin: CGPoint(x: 0, y: 0))
        let right = 2   // row [1, 2]: page 2 is in the right column
        #expect(twoUp.layout.frames[right].minX >= 612)
        let moved = try #require(twoUp.origin(for: PageDestination(pageIndex: right)))
        #expect(moved.x == twoUp.layout.frames[right].minX)
        // A left-hand page is in view: x stays.
        #expect(try #require(twoUp.origin(for: PageDestination(pageIndex: 3))).x == 0)
    }

    @Test func currentPage() throws {
        var viewport = Self.viewport(.continuous, zoom: 1, top: 59)
        #expect(viewport.currentPage(scrolledToEnd: viewport.isScrolledToEnd) == 0)
        viewport.origin = try #require(viewport.origin(for: PageDestination(pageIndex: 3)))
        #expect(viewport.currentPage(scrolledToEnd: viewport.isScrolledToEnd) == 3)
        // Scrolled to the very end: the last page, even if it's short.
        viewport.origin = viewport.clamped(CGPoint(x: 0, y: 1e9))
        #expect(viewport.isScrolledToEnd)
        #expect(viewport.currentPage(scrolledToEnd: viewport.isScrolledToEnd) == Self.pages.count - 1)

        // Two-up reports a row's first page.
        var twoUp = Self.viewport(.twoUp, zoom: 393 / 1224, top: 59)
        twoUp.origin = try #require(twoUp.origin(for: PageDestination(pageIndex: 6)))
        #expect(twoUp.currentPage(scrolledToEnd: twoUp.isScrolledToEnd) == 5)

        // A document that fits is at its start, not its end.
        let short = Self.viewport(.continuous, pages: [Self.pages[0]], zoom: 0.5, top: 59)
        #expect(!short.isScrolledToEnd)
    }

    @Test func revealWithABand() throws {
        var viewport = Self.viewport(.continuous, zoom: 1, top: 59)
        viewport.origin = try #require(viewport.origin(for: PageDestination(pageIndex: 3)))
        let band: ClosedRange<CGFloat> = (59 + 12)...(852 * 0.45)
        // In the band and fully in view: no scroll.
        let inside = CGRect(x: viewport.origin.x + 20, y: viewport.origin.y + 100, width: 80, height: 14)
        #expect(viewport.origin(revealing: inside, band: band) == nil)
        // Below the band (behind the keyboard): its centre goes 40 % down the band.
        let below = CGRect(x: viewport.origin.x + 20, y: viewport.origin.y + 700, width: 80, height: 14)
        let moved = try #require(viewport.origin(revealing: below, band: band))
        let centre = (below.midY - moved.y) * viewport.zoom
        #expect(abs(centre - (band.lowerBound + (band.upperBound - band.lowerBound) * 0.4)) < 1e-9)
        #expect(moved.x == viewport.origin.x)

        // Zoomed in, a match off to the right is centred horizontally too.
        var zoomed = Self.viewport(.continuous, zoom: 2.5, top: 59)
        zoomed.origin = try #require(zoomed.origin(for: PageDestination(pageIndex: 3)))
        let right = CGRect(x: 500, y: zoomed.origin.y + 60, width: 40, height: 10)
        let centred = try #require(zoomed.origin(revealing: right, band: band))
        #expect(abs((right.midX - centred.x) * 2.5 - 393 / 2) < 1e-9)
    }

    @Test func revealWithoutABandScrollsAsLittleAsItCan() throws {
        var viewport = Self.viewport(.continuous, zoom: 1, top: 52, size: CGSize(width: 900, height: 700))
        viewport.origin = try #require(viewport.origin(for: PageDestination(pageIndex: 3)))
        let shown = viewport.unobscured
        let inside = CGRect(x: shown.midX, y: shown.midY, width: 50, height: 12)
        #expect(viewport.origin(revealing: inside, band: nil) == nil)
        let below = CGRect(x: shown.midX, y: shown.maxY + 300, width: 50, height: 12)
        let moved = try #require(viewport.origin(revealing: below, band: nil))
        var after = viewport
        after.origin = moved
        #expect(abs(after.unobscured.maxY - (below.maxY + Viewport.revealMargin)) < 1e-9)
        let above = CGRect(x: shown.midX, y: shown.minY - 300, width: 50, height: 12)
        after.origin = try #require(viewport.origin(revealing: above, band: nil))
        #expect(abs(after.unobscured.minY - (above.minY - Viewport.revealMargin)) < 1e-9)
    }

    @Test func steppingMovesFourFifthsOfTheUnobscuredHeight() throws {
        var viewport = Self.viewport(.continuous, zoom: 0.64, top: 59, bottom: 80)
        viewport.origin = try #require(viewport.origin(for: PageDestination(pageIndex: 5)))
        let forward = viewport.origin(stepping: true)
        #expect(abs((forward.y - viewport.origin.y) - 0.8 * (852 - 59 - 80) / 0.64) < 1e-9)
        let back = viewport.origin(stepping: false)
        #expect(abs((viewport.origin.y - back.y) - 0.8 * (852 - 59 - 80) / 0.64) < 1e-9)
        // Clamped at the top.
        let top = Self.viewport(.continuous, zoom: 0.64, top: 59)
        #expect(top.origin(stepping: false).y == -59 / 0.64)
    }

    @Test func fitZoom() throws {
        let upright = [Self.pages[0], Self.pages[2], Self.pages[4], Self.pages[6]]   // at most 612 wide as shown
        let continuous = Self.viewport(.continuous, pages: upright, zoom: 1)
        #expect(continuous.fit == 393.0 / 612)
        #expect(continuous.fitZoom(horizontalSafeInsets: 94) == (393.0 - 94) / 612)
        let twoUp = Self.viewport(.twoUp, pages: upright, zoom: 1)
        #expect(twoUp.fit == 393.0 / 1224)
        // Single: the whole page between the insets.
        let single = Self.viewport(.single, pages: [Self.pages[0]], zoom: 1, top: 59, bottom: 34)
        #expect(single.fit == min(393.0 / 612, (852.0 - 59 - 34) / 792))
    }

    @Test func nothingToShowGivesNil() {
        var zeroSize = Self.viewport(.continuous, zoom: 1)
        zeroSize.size = .zero
        var notANumber = Self.viewport(.continuous, zoom: 1)
        notANumber.zoom = .nan
        var noPages = Self.viewport(.continuous, pages: [], zoom: 1)
        noPages.origin = .zero
        for viewport in [zeroSize, notANumber, noPages] {
            #expect(!viewport.isUsable)
            #expect(viewport.origin(for: PageDestination(pageIndex: 0)) == nil)
            #expect(viewport.readingDestination() == nil)
            #expect(viewport.origin(revealing: CGRect(x: 0, y: 0, width: 10, height: 10), band: nil) == nil)
        }
        #expect(zeroSize.fit == nil)
        #expect(noPages.fit == nil)
        let viewport = Self.viewport(.continuous, zoom: 1)
        #expect(viewport.origin(for: PageDestination(pageIndex: 99)) == nil)
        #expect(viewport.origin(revealing: CGRect(x: CGFloat.nan, y: 0, width: 1, height: 1), band: nil) == nil)
    }
}
