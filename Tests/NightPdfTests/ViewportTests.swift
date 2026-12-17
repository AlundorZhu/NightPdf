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
    static let pages: [PageGeometry] = try! HayroDocument(data: TestPDF.make(pages: (0..<12).map { index in
        let crop = index % 3 == 1 ? " /CropBox [50 100 400 600]" : ""
        return "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792]\(crop) /Rotate \(rotations[index % 4]) >>"
    })).pages

    static func viewport(_ mode: DocumentLayout.Mode, pages: [PageGeometry] = pages, zoom: CGFloat,
                         top: CGFloat = 0, bottom: CGFloat = 0, size: CGSize = iPhone,
                         origin: CGPoint? = nil) -> Viewport {
        let layout = DocumentLayout(pageSizes: pages.map(\.size), mode: mode)
        var viewport = Viewport(layout: layout, pages: pages, zoom: zoom, origin: .zero, size: size,
                                insets: (top, 0, bottom, 0))
        viewport.origin = origin.map { viewport.clamped($0) } ?? viewport.start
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
        for mode in [DocumentLayout.Mode.continuous, .horizontal] {
            for zoom in [0.5, 0.64, 1, 2.5, 8] as [CGFloat] {
                for top in [0, 59, 120] as [CGFloat] {
                    let start = Self.viewport(mode, zoom: zoom, top: top, bottom: 40)
                    for page in Self.pages.indices {
                        for destination in Self.destinations(page: page, geometry: Self.pages[page]) {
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
        #expect(cases == 2 * 5 * 3 * 12 * 4)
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

    @Test func startEndAndTheScrollRangePastThem() throws {
        let viewport = Self.viewport(.continuous, zoom: 1, top: 59, bottom: 40)
        let height = viewport.layout.size.height, last = Self.pages.count - 1
        let start: CGFloat = 792 - 59
        #expect(viewport.start.y == start, "the first page's margin at the bar, its length of padding above")
        let first = try #require(viewport.origin(for: PageDestination(pageIndex: 0)))
        #expect(first.y == viewport.start.y, "a jump to the first page stops at the start")
        #expect(abs(viewport.end.y - (height - 612 - 852 + 40)) < 1e-9, "the last page's margin at the bottom bar")
        let lastStart = try #require(viewport.origin(for: PageDestination(pageIndex: last)))
        #expect(abs(lastStart.y - (viewport.layout.frames[last].minY - 59 - 12)) < 1e-9
                && lastStart.y > viewport.end.y, "the last page's start on the reading line, past the end")
        let bottom = CGPoint(x: 0, y: Self.pages[last].size.height).applying(Self.pages[last].fromDisplay)
        let lastEnd = try #require(viewport.origin(for: PageDestination(pageIndex: last, left: bottom.x,
                                                                         top: bottom.y)))
        #expect(abs(lastEnd.y - (height - 852 + 40)) < 1e-9, "its end can't reach the line: the range's end")
        #expect(viewport.clamped(CGPoint(x: 0, y: -1000)).y == -59)
        #expect(abs(viewport.clamped(CGPoint(x: 0, y: 1e9)).y - (height - 852 + 40)) < 1e-9)
        let row = Self.viewport(.horizontal, zoom: 1, top: 59, bottom: 40)
        #expect(row.start.x == 612 && abs(row.end.x - (row.layout.span.upperBound - 393)) < 1e-9)
    }

    @Test func clampingLeavesAStripOfTheDocumentInViewAndCentresAPage() {
        // Zoomed out: the document is narrower than the view.
        let viewport = Self.viewport(.continuous, zoom: 0.25, size: CGSize(width: 800, height: 600))
        let width = viewport.layout.size.width   // the widest page as shown: 792
        #expect(viewport.clamped(CGPoint(x: 1e9, y: 0)).x == width - 48 / 0.25)
        #expect(abs(viewport.clamped(CGPoint(x: -1e9, y: 0)).x - -(800 - 48) / 0.25) < 1e-9)
        #expect(viewport.clamped(CGPoint(x: -1000, y: 0)).x == -1000)
        let x = viewport.clamped(CGPoint(x: 500, y: 0), centred: true).x
        #expect(abs((-x * 0.25) - (800 - width * 0.25) / 2) < 1e-9)
        let row = Self.viewport(.horizontal, zoom: 0.25, size: CGSize(width: 800, height: 600))
        let height = row.layout.size.height
        #expect(row.clamped(CGPoint(x: 0, y: 1e9)).y == height - 48 / 0.25)
        #expect(abs(row.clamped(CGPoint(x: 0, y: -1e9)).y - -(600 - 48) / 0.25) < 1e-9)
        #expect(row.clamped(CGPoint(x: 0, y: -1000)).y == -1000)
        let y = row.clamped(CGPoint(x: 0, y: 500), centred: true).y
        #expect(abs((-y * 0.25) - (600 - height * 0.25) / 2) < 1e-9)
        // At the fit, the document fills the width exactly, and still moves.
        let fit = Self.viewport(.continuous, zoom: 393 / width)
        #expect(abs(fit.clamped(CGPoint(x: 30, y: 0)).x - 30) < 1e-9)
    }

    @Test func jumpsKeepXWhenThePageIsInView() throws {
        // Continuous, zoomed in and scrolled right: every page is in view
        // horizontally, so x stays.
        let continuous = Self.viewport(.continuous, zoom: 2.5, origin: CGPoint(x: 300, y: 0))
        #expect(continuous.origin.x == 300)
        #expect(try #require(continuous.origin(for: PageDestination(pageIndex: 6))).x == 300)
    }

    @Test func currentPage() throws {
        var viewport = Self.viewport(.continuous, zoom: 1, top: 59)
        #expect(viewport.currentPage(scrolledToEnd: viewport.isScrolledToEnd) == 0)
        viewport.origin = try #require(viewport.origin(for: PageDestination(pageIndex: 3)))
        #expect(viewport.currentPage(scrolledToEnd: viewport.isScrolledToEnd) == 3)
        // Scrolled to the end, or past it: the last page, even if it's short.
        viewport.origin = viewport.end
        #expect(viewport.isScrolledToEnd)
        #expect(viewport.currentPage(scrolledToEnd: viewport.isScrolledToEnd) == Self.pages.count - 1)
        viewport.origin = viewport.clamped(CGPoint(x: 0, y: 1e9))
        #expect(viewport.isScrolledToEnd)
        #expect(viewport.currentPage(scrolledToEnd: viewport.isScrolledToEnd) == Self.pages.count - 1)

        // A document that fits is at its start, not its end.
        let short = Self.viewport(.continuous, pages: [Self.pages[0]], zoom: 0.5, top: 59)
        #expect(!short.isScrolledToEnd)
        var row = Self.viewport(.horizontal, zoom: 1, top: 59)
        row.origin = row.clamped(CGPoint(x: 1e9, y: 0))
        #expect(row.isScrolledToEnd)
        #expect(row.currentPage(scrolledToEnd: row.isScrolledToEnd) == Self.pages.count - 1)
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
        let row = Self.viewport(.horizontal, zoom: 0.64, top: 59, bottom: 80)
        #expect(abs((row.origin(stepping: true).x - row.origin.x) - 0.8 * 393 / 0.64) < 1e-9)
    }

    @Test func fitZoom() throws {
        let upright = [Self.pages[0], Self.pages[2], Self.pages[4], Self.pages[6]]   // at most 612 wide as shown
        let continuous = Self.viewport(.continuous, pages: upright, zoom: 1)
        #expect(continuous.fit == 393.0 / 612)
        #expect(continuous.fitZoom(horizontalSafeInsets: 94) == (393.0 - 94) / 612)
        let row = Self.viewport(.horizontal, pages: [Self.pages[0], Self.pages[1]], zoom: 1, top: 59, bottom: 34,
                                size: CGSize(width: 852, height: 393))
        #expect(row.fit == (393.0 - 59 - 34) / 792)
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
            #expect(viewport.origin(revealing: CGRect(x: 0, y: 0, width: 10, height: 10), band: 0...100) == nil)
        }
        #expect(zeroSize.fit == nil)
        #expect(noPages.fit == nil)
        let viewport = Self.viewport(.continuous, zoom: 1)
        #expect(viewport.origin(for: PageDestination(pageIndex: 99)) == nil)
        #expect(viewport.origin(revealing: CGRect(x: CGFloat.nan, y: 0, width: 1, height: 1), band: 0...100) == nil)
    }
}
