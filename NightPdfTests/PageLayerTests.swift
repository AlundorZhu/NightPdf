//
//  PageLayerTests.swift
//  NightPdfTests
//

import CoreGraphics
import Foundation
import QuartzCore
import Testing
@testable import NightPdf

/// Page layers: tiles land the right way up whichever way the context's y
/// axis points, dark pages stay dark to their edges, settings replace tiles,
/// and the document view keeps a layer for every visible page.
///
/// On the main actor, as in the app: a tiled layer changed on a thread
/// without a run loop stopped Core Animation drawing every other tiled layer
/// in the process while it kept making tiles for them (a 600-page scroll in
/// the memory suite reached 10 GB).
@MainActor @Suite(.timeLimit(.minutes(1)))
struct PageLayerTests {
    /// 200 x 100 points: a black square at the top left, a gray one at the top right.
    static let markers = TestPDF.make(
        pages: ["<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] /Contents {0} 0 R >>"],
        extras: [[TestPDF.stream("0 g 0 80 20 20 re f 0.5 g 180 80 20 20 re f")]])

    static let blank = TestPDF.make(pages: ["<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>"])

    /// A bitmap filled with red, its context set up as Core Animation sets up
    /// a layer's: `scale` pixels per point, y down (iOS, flipped Mac hosts)
    /// or y up (other Mac layers). In Core Animation's tile format
    /// (premultiplied BGRA, which hayro renders into directly) or RGBA
    /// (drawn as an image).
    static func context(width: Int, height: Int, scale: CGFloat, yDown: Bool,
                        tileFormat: Bool = false) throws -> CGContext {
        let info = tileFormat ? CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            : CGImageAlphaInfo.premultipliedLast.rawValue
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: info))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        if yDown {
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: scale, y: -scale)
        } else {
            context.scaleBy(x: scale, y: scale)
        }
        return context
    }

    /// RGB of a pixel, (0, 0) = top left.
    static func pixel(_ pixels: [UInt8], width: Int, _ x: Int, _ y: Int) -> (UInt8, UInt8, UInt8) {
        let offset = (y * width + x) * 4
        return (pixels[offset], pixels[offset + 1], pixels[offset + 2])
    }

    @Test(arguments: [true, false], [true, false])
    func tileMarkerLandsTopLeft(yDown: Bool, tileFormat: Bool) throws {
        let document = try HayroDocument(data: Self.markers)
        let layer = TiledPageLayer(document: document, pageIndex: 0, night: false)
        layer.bounds = CGRect(x: 0, y: 0, width: 200, height: 100)
        let context = try Self.context(width: 400, height: 200, scale: 2, yDown: yDown, tileFormat: tileFormat)
        layer.draw(in: context)
        let pixels = TestPDF.rgba(try #require(context.makeImage()))
        func isBlack(_ p: (UInt8, UInt8, UInt8)) -> Bool { max(p.0, p.1, p.2) < 40 }
        func isWhite(_ p: (UInt8, UInt8, UInt8)) -> Bool { min(p.0, p.1, p.2) > 215 }
        func isGray(_ p: (UInt8, UInt8, UInt8)) -> Bool { [p.0, p.1, p.2].allSatisfy { (100...160).contains($0) } }
        #expect(isBlack(Self.pixel(pixels, width: 400, 10, 10)), "top left")
        #expect(isGray(Self.pixel(pixels, width: 400, 390, 10)), "top right")
        #expect(isWhite(Self.pixel(pixels, width: 400, 10, 190)), "bottom left")
        #expect(isWhite(Self.pixel(pixels, width: 400, 200, 100)), "middle")
    }

    /// Core Animation draws one tile at a time, clipped to it: only that
    /// part of the page is rendered, in its place.
    @Test(arguments: [true, false], [true, false])
    func aTileDrawsItsOwnPartInPlace(yDown: Bool, tileFormat: Bool) throws {
        let document = try HayroDocument(data: Self.markers)
        let layer = TiledPageLayer(document: document, pageIndex: 0, night: false)
        layer.bounds = CGRect(x: 0, y: 0, width: 200, height: 100)
        let context = try Self.context(width: 400, height: 200, scale: 2, yDown: yDown, tileFormat: tileFormat)
        // The top-right quarter of the page, in the layer's own coordinates.
        context.clip(to: CGRect(x: 100, y: yDown ? 0 : 50, width: 100, height: 50))
        layer.draw(in: context)
        let pixels = TestPDF.rgba(try #require(context.makeImage()))
        let topRight = Self.pixel(pixels, width: 400, 390, 10)
        #expect([topRight.0, topRight.1, topRight.2].allSatisfy { (100...160).contains($0) }, "gray marker")
        #expect(Self.pixel(pixels, width: 400, 10, 10) == (255, 0, 0), "top left not drawn")
        #expect(Self.pixel(pixels, width: 400, 390, 190) == (255, 0, 0), "bottom right not drawn")
        let inside = Self.pixel(pixels, width: 400, 300, 60)
        #expect(min(inside.0, inside.1, inside.2) > 215, "white page inside the tile")
    }

    /// Rendered into the tile's bitmap, a tile has the pixels it has drawn as
    /// an image, partial tiles at the page's edges included.
    @Test(arguments: [true, false], [false, true])
    func tilesRenderedIntoTheBitmapMatchTilesDrawnAsImages(yDown: Bool, night: Bool) throws {
        let document = try HayroDocument(data: Self.markers)
        let layer = TiledPageLayer(document: document, pageIndex: 0, night: night)
        layer.bounds = CGRect(x: 0, y: 0, width: 200, height: 100)
        var images: [[UInt8]] = []
        for tileFormat in [false, true] {
            let context = try Self.context(width: 400, height: 200, scale: 2, yDown: yDown, tileFormat: tileFormat)
            context.clip(to: CGRect(x: 50, y: 25, width: 150, height: 75))
            let before = TiledPageLayer.allDrawn.withLock { $0.inPlace }
            layer.draw(in: context)
            if tileFormat {
                #expect(TiledPageLayer.allDrawn.withLock { $0.inPlace } > before, "rendered in place")
            }
            images.append(TestPDF.rgba(try #require(context.makeImage())))
        }
        let differing = zip(images[0], images[1]).filter { abs(Int($0) - Int($1)) > 1 }.count
        #expect(differing == 0, "\(differing) channel values differ")
    }

    /// Core Animation makes each level whole pixels both ways, so down the
    /// page a tile may be scaled a hair differently than across (59.40186
    /// for 59.40105, seen at a 6K window's zoom): it still renders in place,
    /// as it draws as an image. Drawn as images, such tiles left 4 MB each
    /// with Core Graphics for good (128 MB in the 6K zoom cycles).
    @Test func tilesScaledAHairDifferentlyDownThePageRenderInPlace() throws {
        let document = try HayroDocument(data: TestPDF.make(
            pages: ["<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] /Contents {0} 0 R >>"],
            extras: [[TestPDF.stream("0 g 0 0 20 20 re f 0.5 g 180 0 20 20 re f")]]))
        let layer = TiledPageLayer(document: document, pageIndex: 0, night: false)
        layer.bounds = CGRect(x: 0, y: 0, width: 200, height: 100)
        var images: [[UInt8]] = []
        for tileFormat in [false, true] {
            let info = tileFormat ? CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
                : CGImageAlphaInfo.premultipliedLast.rawValue
            let context = try #require(CGContext(data: nil, width: 1024, height: 256, bitsPerComponent: 8, bytesPerRow: 0,
                                                 space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info))
            context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 1024, height: 256))
            // The page's lower half, y down, at 5.1195 across and 5.12 down.
            context.concatenate(CGAffineTransform(a: 5.1195, b: 0, c: 0, d: -5.12, tx: 0, ty: 512))
            let before = TiledPageLayer.allDrawn.withLock { $0.inPlace }
            layer.draw(in: context)
            if tileFormat {
                #expect(TiledPageLayer.allDrawn.withLock { $0.inPlace } > before, "rendered in place")
            }
            images.append(TestPDF.rgba(try #require(context.makeImage())))
        }
        let differing = zip(images[0], images[1]).filter { abs(Int($0) - Int($1)) > 1 }.count
        #expect(differing == 0, "\(differing) channel values differ")
        #expect(Self.pixel(images[1], width: 1024, 50, 200) == (0, 0, 0), "the black square, bottom left")
    }

    /// 612 x 792 points at 0.3334 is 204.04 x 264.05 pixels: the last row
    /// and column are partly outside the page and must still be dark.
    @Test func nightBlankPageIsDarkToItsEdges() throws {
        let document = try HayroDocument(data: Self.blank)
        let layer = TiledPageLayer(document: document, pageIndex: 0, night: true)
        layer.bounds = CGRect(x: 0, y: 0, width: 612, height: 792)
        let (width, height) = (205, 265)
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 0.3334, y: -0.3334)
        layer.draw(in: context)
        let pixels = TestPDF.rgba(try #require(context.makeImage()))
        for y in [0, height / 2, height - 1] {
            for x in [0, width / 2, width - 1] {
                let (r, g, b) = Self.pixel(pixels, width: width, x, y)
                #expect(max(r, g, b) < 60, "pixel (\(x), \(y)) is (\(r), \(g), \(b)), not dark")
            }
        }
    }

    @Test func settingsReplaceTheTiles() throws {
        let document = try HayroDocument(data: Self.blank)
        let scale = PageLayer.renderScale(backing: 2, zoom: 0.5)
        let layer = PageLayer(document: document, pageIndex: 0, night: false, renderScale: scale)
        let light = try #require(layer.tiles)
        #expect(!light.night && light.contentsScale == scale && light.superlayer === layer)
        #expect(layer.bounds.size == CGSize(width: 612, height: 792))
        #expect(layer.shadowOpacity > 0 && layer.backgroundColor == PageLayer.lightPaper)

        layer.setNight(true)
        let dark = try #require(layer.tiles)
        #expect(dark !== light && dark.night && light.superlayer == nil)
        #expect(layer.isNight && layer.shadowOpacity == 0 && layer.backgroundColor == PageLayer.nightPaper)
        layer.setNight(true)
        #expect(layer.tiles === dark, "same colors: same tiles")

        layer.setRenderScale(3)
        let rescaled = try #require(layer.tiles)
        #expect(rescaled !== dark && rescaled.contentsScale == 3 && rescaled.night)

        // Recycled for another page: new tiles, no shapes left over.
        layer.setHighlights([Quad(p0: .zero, p1: CGPoint(x: 10, y: 0), p2: CGPoint(x: 10, y: 10), p3: CGPoint(x: 0, y: 10))],
                            current: [])
        #expect(layer.matches.path != nil)
        layer.show(document: document, pageIndex: 0, night: false, renderScale: scale)
        #expect(layer.tiles !== rescaled && layer.matches.path == nil && layer.tiles?.night == false)
    }

    @Test func highlightsAreInThePagesDisplaySpace() throws {
        // A page rotated a quarter turn: user-space text runs up the screen.
        let rotated = TestPDF.make(pages: ["<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Rotate 90 >>"])
        let document = try HayroDocument(data: rotated)
        let layer = PageLayer(document: document, pageIndex: 0, night: false, renderScale: 2)
        let quad = Quad(p0: CGPoint(x: 100, y: 700), p1: CGPoint(x: 160, y: 700),
                        p2: CGPoint(x: 160, y: 712), p3: CGPoint(x: 100, y: 712))
        layer.setHighlights([], current: [quad])
        let box = try #require(layer.current.path?.boundingBox)
        let expected = quad.bounds.applying(document.pages[0].toDisplay).insetBy(dx: -1, dy: -1)
        #expect(abs(box.minX - expected.minX) < 1e-6 && abs(box.minY - expected.minY) < 1e-6)
        #expect(abs(box.width - expected.width) < 1e-6 && abs(box.height - expected.height) < 1e-6)
        #expect(layer.matches.path == nil)
    }

    /// Whole tiles at the level Core Animation draws: the smallest at or
    /// above the scale shown, from 1/128 × the render base up to the base,
    /// never above it (zoomed further in, the base's tiles are magnified).
    @Test func tileBytesNeededFollowTheLevelDrawn() throws {
        let layer = TiledPageLayer(document: try HayroDocument(data: Self.blank), pageIndex: 0, night: false)
        layer.bounds = CGRect(x: 0, y: 0, width: 612, height: 792)
        layer.contentsScale = 2
        #expect(layer.levelsOfDetailBias == 0 && layer.levelsOfDetail == 8)
        let tile = 1024 * 1024 * 4
        let page = layer.bounds
        #expect(layer.bytesNeeded(toShow: page, deviceScale: 2) == 4 * tile, "level 0: 512 pt tiles, 2 × 2")
        #expect(layer.bytesNeeded(toShow: page, deviceScale: 2.1) == 4 * tile, "still level 0, magnified")
        #expect(layer.bytesNeeded(toShow: page, deviceScale: 1000) == 4 * tile, "no level above the base")
        #expect(layer.bytesNeeded(toShow: page, deviceScale: 1) == tile, "level -1: one 1024 pt tile")
        #expect(layer.levelScale(for: 0.001) == 2.0 / 128, "the lowest level")
        #expect(layer.bytesNeeded(toShow: CGRect(x: 500, y: 0, width: 50, height: 50), deviceScale: 2) == 2 * tile,
                "a rect across a tile edge")
        #expect(layer.bytesNeeded(toShow: CGRect(x: 700, y: 0, width: 10, height: 10), deviceScale: 2) == 0,
                "off the page")
        layer.contentsScale = 300
        #expect(layer.levelScale(for: 1000) == 300, "the base, however far in")
    }

    /// A refresh draws new tiles over the old ones, which go once the new
    /// ones cover what is shown, however long that takes; dropping tiles
    /// off screen takes them at once.
    @Test func refreshedTilesReplaceTheOldOnesWhenDrawn() throws {
        let document = try HayroDocument(data: Self.markers)
        let layer = PageLayer(document: document, pageIndex: 0, night: false, renderScale: 2)
        let old = try #require(layer.tiles)
        let context = try Self.context(width: 400, height: 200, scale: 2, yDown: true)
        old.draw(in: context)
        #expect(old.drawnBytes == 400 * 200 * 4 && layer.tileBytes == old.drawnBytes)

        let shown = CGRect(x: 10, y: 20, width: 100, height: 50)
        layer.refreshTiles(showing: shown)
        let new = try #require(layer.tiles)
        let clip = try #require(old.superlayer)
        #expect(new !== old && new.superlayer === layer && clip.superlayer === layer, "new tiles over the old")
        #expect((layer.sublayers?.firstIndex(of: clip) ?? .max) < (layer.sublayers?.firstIndex(of: new) ?? -1))
        #expect(clip.masksToBounds && clip.frame == shown && old.frame.origin == CGPoint(x: -10, y: -20),
                "the old tiles stay where they were, clipped to what was shown")
        #expect(layer.isRefreshingTiles && !layer.finishRefreshingTiles(showing: shown, deviceScale: 2),
                "nothing new drawn yet")
        // A tile beside what is shown, then one over half of it.
        let corner = try Self.context(width: 400, height: 200, scale: 2, yDown: true)
        corner.clip(to: CGRect(x: 150, y: 0, width: 50, height: 100))
        new.draw(in: corner)
        let half = try Self.context(width: 400, height: 200, scale: 2, yDown: true)
        half.clip(to: CGRect(x: 0, y: 0, width: 60, height: 100))
        new.draw(in: half)
        #expect(!layer.finishRefreshingTiles(showing: shown, deviceScale: 2) && layer.isRefreshingTiles,
                "part of what is shown is still only in the old tiles")
        let missing = new.missing(in: shown, deviceScale: 2)
        #expect(missing.count == 1 && abs((missing.first?.minX ?? 0) - 60) <= 0.5 && missing.first?.maxX == 110
                && missing.first?.minY == 20 && missing.first?.maxY == 70, "the rest: \(missing)")
        #expect(!layer.finishRefreshingTiles(showing: shown, deviceScale: 1), "nothing drawn at half the scale")
        new.draw(in: context)
        #expect(layer.finishRefreshingTiles(showing: shown, deviceScale: 2) && !layer.isRefreshingTiles,
                "what is shown is drawn")
        #expect(old.superlayer == nil || clip.superlayer == nil)
        #expect(new.superlayer === layer && layer.tileBytes == new.drawnBytes)
        layer.refreshTiles(showing: CGRect(x: 1000, y: 0, width: 10, height: 10))
        #expect(!layer.isRefreshingTiles, "nothing of the page on screen: nothing to keep")

        let current = layer.tiles
        layer.dropTiles()
        #expect(layer.tiles !== current && current?.superlayer == nil && layer.tileBytes == 0)
        layer.clear()
        #expect(layer.tiles == nil && layer.document == nil && layer.sublayers?.contains { $0 is TiledPageLayer } == false)
    }

    /// The old tiles of a refresh go once the new ones cover what the old
    /// still show (what was on screen as it began, as when zooming out):
    /// elsewhere they show nothing, however much of the page is undrawn.
    @Test func oldTilesGoOnceTheNewOnesCoverWhatTheyShow() throws {
        let layer = PageLayer(document: try HayroDocument(data: Self.markers), pageIndex: 0, night: false, renderScale: 2)
        let old = try #require(layer.tiles)
        old.draw(in: try Self.context(width: 400, height: 200, scale: 2, yDown: true))
        layer.refreshTiles(showing: CGRect(x: 60, y: 30, width: 40, height: 20), renderScale: 1)
        let new = try #require(layer.tiles)
        let page = layer.bounds
        #expect(!layer.finishRefreshingTiles(showing: page, deviceScale: 1), "nothing new drawn yet")
        let part = try Self.context(width: 200, height: 100, scale: 1, yDown: true)
        part.clip(to: CGRect(x: 50, y: 25, width: 60, height: 30))
        new.draw(in: part)
        #expect(!new.missing(in: page, deviceScale: 1).isEmpty, "the rest of the page is still to draw")
        #expect(layer.finishRefreshingTiles(showing: page, deviceScale: 1) && !layer.isRefreshingTiles)
        #expect(layer.tileBytes == new.drawnBytes, "the old tiles are gone")
    }

    /// The zoom moving on while new tiles are drawn: a page never holds more
    /// than two sets. New tiles showing less of what is on screen than the
    /// old ones start over at the new scale (however much they drew
    /// elsewhere) and the old ones stay under them; new tiles showing as much
    /// take their place under the next.
    @Test func aRefreshDuringARefreshKeepsTwoSetsOfTilesAtMost() throws {
        let layer = PageLayer(document: try HayroDocument(data: Self.markers), pageIndex: 0, night: false, renderScale: 2)
        func tiledLayers() -> [TiledPageLayer] {
            (layer.sublayers ?? []).flatMap { [$0] + ($0.sublayers ?? []) }.compactMap { $0 as? TiledPageLayer }
        }
        let first = try #require(layer.tiles)
        first.draw(in: try Self.context(width: 400, height: 200, scale: 2, yDown: true))
        let shown = CGRect(x: 0, y: 0, width: 200, height: 100)
        layer.refreshTiles(showing: shown, renderScale: 3)
        let second = try #require(layer.tiles)
        layer.refreshTiles(showing: shown, renderScale: 4)
        let third = try #require(layer.tiles)
        #expect(third !== second && second.superlayer == nil && second.contents == nil, "undrawn tiles start over")
        #expect(first.superlayer?.superlayer === layer, "the drawn ones stay under the new ones")
        #expect(layer.isRefreshingTiles && tiledLayers().count == 2 && third.contentsScale == 4)

        let beside = try Self.context(width: 800, height: 400, scale: 4, yDown: true)
        beside.clip(to: CGRect(x: 100, y: 0, width: 100, height: 100))
        third.draw(in: beside)
        #expect(third.drawnBytes > first.drawnBytes)
        layer.refreshTiles(showing: CGRect(x: 0, y: 0, width: 100, height: 100), renderScale: 4)
        let fourth = try #require(layer.tiles)
        #expect(fourth !== third && third.superlayer == nil && first.superlayer?.superlayer === layer,
                "more drawn, but none of it on screen: the old ones stay")

        fourth.draw(in: try Self.context(width: 800, height: 400, scale: 4, yDown: true))
        layer.refreshTiles(showing: shown, renderScale: 5)
        #expect(first.superlayer == nil && first.contents == nil, "the old ones go")
        #expect(fourth.superlayer?.superlayer === layer && tiledLayers().count == 2, "the new ones take their place")
        #expect(layer.tileBytes == fourth.drawnBytes)

        layer.dropRetiringTiles()
        #expect(!layer.isRefreshingTiles && fourth.superlayer == nil && tiledLayers().count == 1)
    }

    /// Tiles taken off a page are emptied at once, or Core Animation keeps
    /// what they drew for an unbounded while, and render nothing more for
    /// the tiles it still had queued.
    @Test func droppedTilesAreEmptiedAndRenderNothingMore() throws {
        let layer = PageLayer(document: try HayroDocument(data: Self.markers), pageIndex: 0, night: false, renderScale: 2)
        let old = try #require(layer.tiles)
        let image: CGImage = try #require(try Self.context(width: 4, height: 4, scale: 1, yDown: false).makeImage())
        old.contents = image
        layer.dropTiles()
        #expect(old.contents == nil && old.superlayer == nil && layer.tiles !== old)
        let context = try Self.context(width: 400, height: 200, scale: 2, yDown: true, tileFormat: true)
        old.draw(in: context)
        let pixels = TestPDF.rgba(try #require(context.makeImage()))
        #expect(Self.pixel(pixels, width: 400, 200, 100) == (255, 0, 0), "not rendered")
        #expect(old.drawnBytes == 400 * 200 * 4, "but counted: Core Animation keeps the tile")
    }

    /// A tile drawn again (asked for again, see `TiledPageLayer.redraw`)
    /// takes the place of the one before: its pixels count once. One whose
    /// render fails shows the paper: it is missing again.
    @Test func aTileDrawnAgainCountsOnce() throws {
        let document = try HayroDocument(data: Self.markers)
        let layer = PageLayer(document: document, pageIndex: 0, night: false, renderScale: 2)
        let tiles = try #require(layer.tiles)
        for _ in 0..<3 { tiles.draw(in: try Self.context(width: 400, height: 200, scale: 2, yDown: true)) }
        #expect(tiles.drawnBytes == 400 * 200 * 4 && layer.tileBytes == tiles.drawnBytes)
        #expect(tiles.missing(in: tiles.bounds, deviceScale: 2).isEmpty)
        #if DEBUG
        let key = ObjectIdentifier(document)
        TiledPageLayer.lostTiles.withLock { $0[key] = 1 }
        defer { TiledPageLayer.lostTiles.withLock { $0[key] = nil } }
        tiles.draw(in: try Self.context(width: 400, height: 200, scale: 2, yDown: true))
        #expect(tiles.drawnBytes == 400 * 200 * 4)
        #expect(!tiles.missing(in: tiles.bounds, deviceScale: 2).isEmpty, "lost on the way: blank again")
        #endif
    }

    @Test func renderScaleIsBackingTimesZoomWithHeadroom() {
        #expect(abs(PageLayer.renderScale(backing: 3, zoom: 0.64) - 1.9392) < 1e-12)
        #expect(abs(PageLayer.renderScale(backing: 2, zoom: 1) - 2.02) < 1e-12)
    }

    /// 60 small pages, two-up, 15 rows (30 pages) visible, as when zoomed far
    /// out: every visible page gets a layer, never capped; the margin is.
    @Test func everyVisiblePageGetsALayer() throws {
        let pages = TestPDF.make(pages: Array(repeating: "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 250] >>",
                                              count: 60))
        let view = DocumentView(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        view.document = try HayroDocument(data: pages)
        view.layoutMode = .twoUp
        let layout = view.layout
        let container = try #require(view.platformContainerLayer)
        let visible = CGRect(x: 0, y: layout.rows[1].y, width: layout.size.width,
                             height: layout.rows[15].y + layout.rows[15].height - layout.rows[1].y)
        let shown = Set(layout.rows(intersecting: visible).flatMap { Array(layout.rows[$0].pages) })
        #expect(shown.count == 30)

        view.arrangePages(visible: visible)
        let live = view.livePageLayers
        #expect(shown.isSubset(of: Set(live.keys)))
        #expect(live.count <= 30 + DocumentView.marginPageLimit)
        #expect(live.count > 30, "some margin pages")
        for (page, layer) in live {
            #expect(layer.pageIndex == page && layer.frame == layout.frames[page] && layer.superlayer === container)
        }

        // Scrolled to the end: the first pages' layers are recycled.
        let end = CGRect(x: 0, y: layout.size.height - 600, width: layout.size.width, height: 600)
        view.arrangePages(visible: end)
        #expect(view.livePageLayers[0] == nil && view.livePageLayers[59] != nil)
        #expect(container.sublayers?.compactMap { $0 as? PageLayer }.count == view.livePageLayers.count)

        // A new render base re-renders live pages at backing × fit × 1.01.
        view.commitRenderBase(area: CGSize(width: 400, height: 800))
        let fit = try #require(layout.fitScale(viewportWidth: 400))
        let expected = PageLayer.renderScale(backing: view.platformBackingScale, zoom: fit)
        for layer in view.livePageLayers.values {
            #expect(abs((layer.tiles?.contentsScale ?? 0) - expected) < 1e-9)
        }

        // Night pages replace every live page's tiles.
        view.invertsPages = true
        #expect(view.livePageLayers.values.allSatisfy { $0.tiles?.night == true && $0.isNight })
    }
}
