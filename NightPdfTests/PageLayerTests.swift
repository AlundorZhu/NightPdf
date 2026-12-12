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
@Suite(.timeLimit(.minutes(1)))
nonisolated struct PageLayerTests {
    /// 200 x 100 points: a black square at the top left, a gray one at the top right.
    static let markers = TestPDF.make(
        pages: ["<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] /Contents {0} 0 R >>"],
        extras: [[TestPDF.stream("0 g 0 80 20 20 re f 0.5 g 180 80 20 20 re f")]])

    static let blank = TestPDF.make(pages: ["<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>"])

    /// A bitmap filled with red, its context set up as Core Animation sets up
    /// a layer's: `scale` pixels per point, y down (iOS, flipped Mac hosts)
    /// or y up (other Mac layers).
    static func context(width: Int, height: Int, scale: CGFloat, yDown: Bool) throws -> CGContext {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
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

    @Test(arguments: [true, false])
    func tileMarkerLandsTopLeft(yDown: Bool) throws {
        let document = try HayroDocument(data: Self.markers)
        let layer = TiledPageLayer(document: document, pageIndex: 0, night: false)
        layer.bounds = CGRect(x: 0, y: 0, width: 200, height: 100)
        let context = try Self.context(width: 400, height: 200, scale: 2, yDown: yDown)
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
    @Test(arguments: [true, false])
    func aTileDrawsItsOwnPartInPlace(yDown: Bool) throws {
        let document = try HayroDocument(data: Self.markers)
        let layer = TiledPageLayer(document: document, pageIndex: 0, night: false)
        layer.bounds = CGRect(x: 0, y: 0, width: 200, height: 100)
        let context = try Self.context(width: 400, height: 200, scale: 2, yDown: yDown)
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
        let scale = PageLayer.renderScale(backing: 2, fit: 0.5)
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

    @Test func renderScaleIsBackingTimesFitWithHeadroom() {
        #expect(abs(PageLayer.renderScale(backing: 3, fit: 0.64) - 1.9392) < 1e-12)
        #expect(abs(PageLayer.renderScale(backing: 2, fit: 1) - 2.02) < 1e-12)
    }

    /// 60 small pages, two-up, 15 rows (30 pages) visible, as when zoomed far
    /// out: every visible page gets a layer, never capped; the margin is.
    @MainActor @Test func everyVisiblePageGetsALayer() throws {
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
        let expected = PageLayer.renderScale(backing: view.platformBackingScale, fit: fit)
        for layer in view.livePageLayers.values {
            #expect(abs((layer.tiles?.contentsScale ?? 0) - expected) < 1e-9)
        }

        // Night pages replace every live page's tiles.
        view.invertsPages = true
        #expect(view.livePageLayers.values.allSatisfy { $0.tiles?.night == true && $0.isNight })
    }
}
