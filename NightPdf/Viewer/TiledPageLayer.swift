//
//  TiledPageLayer.swift
//  NightPdf
//

import os
import QuartzCore

/// One page's content, drawn in tiles by hayro as Core Animation asks for
/// them, at the level of detail the zoom needs.
///
/// Immutable: a change of page colors or render base replaces the layer, so a
/// tile in flight never mixes two settings. Its bounds are the page's display
/// size in points; `contentsScale` is the render base (backing scale × the
/// zoom the tiles are for × 1.01, see `PageLayer.renderScale`), so level 0 is
/// drawn at that zoom and each level down halves it. There is no level above
/// it: zoomed further in, the tiles are magnified until the page gets new
/// ones at the new base (`DocumentView.limitTiles`). So tiles kept on screen
/// while new ones are drawn never draw more as the zoom grows, and no level
/// asks hayro for more than the base (at most `maxScale`).
nonisolated final class TiledPageLayer: CATiledLayer {
    let document: HayroDocument?
    let pageIndex: Int
    let night: Bool

    /// Tiles in device pixels.
    static let tileSide: CGFloat = 1024
    /// The most device pixels per point hayro renders (`MAX_SCALE`).
    static let maxScale: CGFloat = 256

    /// All layers' tiles since launch (for the memory tests): drawn, their
    /// pixels, the most `draw(in:)` calls in progress at once, and those
    /// rendered straight into Core Animation's bitmap.
    static let allDrawn = OSAllocatedUnfairLock(initialState: (tiles: 0, pixels: 0, inFlight: 0, mostInFlight: 0,
                                                               inPlace: 0))

    #if DEBUG
    /// Tests: documents whose tiles take this much longer to render, as on
    /// a busy device.
    static let renderDelays = OSAllocatedUnfairLock(initialState: [ObjectIdentifier: TimeInterval]())
    #endif

    /// What this layer has drawn. Core Animation keeps every tile it draws,
    /// at every level, for as long as the layer lives: the page layer
    /// replaces it when that grows past what the screen needs.
    struct Drawing {
        var pixels = 0
        var inFlight = 0
        var last: CFTimeInterval = 0
        /// Tiles rendered straight into Core Animation's bitmap.
        var inPlace = 0
        /// Off the page for good (`discard`): tiles Core Animation still
        /// asks for are left empty.
        var isDiscarded = false
    }

    /// Shared with Core Animation's copies, which may be the ones drawing.
    let drawing: OSAllocatedUnfairLock<Drawing>

    override class func fadeDuration() -> CFTimeInterval { 0.1 }

    init(document: HayroDocument, pageIndex: Int, night: Bool) {
        self.document = document
        self.pageIndex = pageIndex
        self.night = night
        drawing = OSAllocatedUnfairLock(initialState: Drawing())
        super.init()
        tileSize = CGSize(width: Self.tileSide, height: Self.tileSide)
        // 1/128 … 1 × the render base: from any zoom the views allow (1/10 …
        // 12 × fit), every smaller one has a level at or above it.
        levelsOfDetail = 8
        levelsOfDetailBias = 0
        // Here, not on the page layer, whose shadow would be clipped.
        masksToBounds = true
        anchorPoint = .zero
        needsDisplayOnBoundsChange = true
    }

    /// Core Animation's copies (presentation layers).
    override init(layer: Any) {
        let other = layer as? TiledPageLayer
        document = other?.document
        pageIndex = other?.pageIndex ?? 0
        night = other?.night ?? false
        drawing = other?.drawing ?? OSAllocatedUnfairLock(initialState: Drawing())
        super.init(layer: layer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Taken off its page: tiles asked for from now on are not rendered.
    /// Core Animation may still have a page's worth queued, each of which
    /// would render for nothing and keep the document (its parse and its
    /// workers' caches) alive until the queue drains.
    func discard() {
        drawing.withLock { $0.isDiscarded = true }
    }

    /// The bytes of the tiles drawn so far.
    var drawnBytes: Int {
        drawing.withLock { $0.pixels } * 4
    }

    /// Whether the tiles asked for are drawn: some were, none is being
    /// drawn, and none was for a moment.
    var isSettled: Bool {
        let now = CACurrentMediaTime()
        return drawing.withLock { $0.pixels > 0 && $0.inFlight == 0 && now - $0.last > 0.1 }
    }

    /// The most tile bytes Core Animation draws to show `rect` (in the
    /// layer's points) at `deviceScale` pixels per point: whole tiles at the
    /// level it picks, the smallest at or above that scale.
    func bytesNeeded(toShow rect: CGRect, deviceScale: CGFloat) -> Int {
        let rect = rect.intersection(bounds)
        guard !rect.isNull, !rect.isEmpty, deviceScale > 0, contentsScale > 0 else { return 0 }
        let side = Self.tileSide / levelScale(for: deviceScale)
        let columns = (rect.maxX / side).rounded(.up) - (rect.minX / side).rounded(.down)
        let rows = (rect.maxY / side).rounded(.up) - (rect.minY / side).rounded(.down)
        return Int(columns * rows) * Int(Self.tileSide * Self.tileSide) * 4
    }

    /// Device pixels per point of the level Core Animation draws to show
    /// the layer at `deviceScale`: the smallest at or above it, or the base
    /// (magnified). Over `deviceScale`, the tiles hold that ratio squared
    /// times the pixels the screen shows.
    func levelScale(for deviceScale: CGFloat) -> CGFloat {
        let bias = CGFloat(levelsOfDetailBias)
        let level = min(max((log2(deviceScale / contentsScale) - 0.0001).rounded(.up), bias - CGFloat(levelsOfDetail) + 1), bias)
        return contentsScale * pow(2, level)
    }

    /// Runs on Core Animation's drawing threads and blocks there until
    /// hayro has rendered the tile.
    override func draw(in context: CGContext) {
        drawing.withLock { $0.inFlight += 1 }
        Self.allDrawn.withLock {
            $0.inFlight += 1
            $0.mostInFlight = max($0.mostInFlight, $0.inFlight)
        }
        defer {
            let now = CACurrentMediaTime()
            drawing.withLock {
                $0.inFlight -= 1
                $0.last = now
            }
            Self.allDrawn.withLock { $0.inFlight -= 1 }
        }
        let clip = context.boundingBoxOfClipPath.intersection(bounds)
        guard !clip.isNull, !clip.isEmpty else { return }
        // Device pixels per layer point: the level of detail × contentsScale.
        // Core Animation makes each level whole pixels both ways, so down the
        // page it may be a hair off across (59.40186 for 59.40105): the tile's
        // rows follow its own, and hayro renders at the one across (under a
        // pixel apart over a whole page).
        let scale = hypot(context.ctm.a, context.ctm.b)
        let scaleY = hypot(context.ctm.c, context.ctm.d)
        guard scale.isFinite, scale > 0, scaleY.isFinite, scaleY > 0 else { return }
        // Page display space is y-down. The layer's space is y-down when the
        // context flips it (iOS, flipped Mac hosts), y-up otherwise.
        let flipped = context.ctm.d < 0
        let top = flipped ? clip.minY : bounds.height - clip.maxY
        let pixels = CGRect(x: clip.minX * scale, y: top * scaleY,
                            width: clip.width * scale, height: clip.height * scaleY).integral
        let tile = HayroDocument.Tile(pageIndex: pageIndex, scale: scale, origin: pixels.origin,
                                      width: Int(pixels.width), height: Int(pixels.height), night: night)
        // Core Animation keeps the tile whether or not hayro fills it.
        drawing.withLock { $0.pixels += tile.width * tile.height }
        Self.allDrawn.withLock {
            $0.tiles += 1
            $0.pixels += tile.width * tile.height
        }
        guard let document, !drawing.withLock({ $0.isDiscarded }) else { return }   // the paper shows instead
        #if DEBUG
        if let delay = Self.renderDelays.withLock({ $0[ObjectIdentifier(document)] }) {
            Thread.sleep(forTimeInterval: delay)
            guard !drawing.withLock({ $0.isDiscarded }) else { return }
        }
        #endif

        // Exactly the rendered pixels, back in points: not `clip`, which
        // `.integral` may have grown, and drawing into it would rescale the
        // image (blurry, shifted partial tiles at the page's edges).
        let display = CGRect(x: pixels.minX / scale, y: pixels.minY / scaleY,
                             width: pixels.width / scale, height: pixels.height / scaleY)
        // Core Animation's tile bitmaps are premultiplied BGRA in sRGB, as
        // the tiles are: hayro renders into the bitmap itself.
        if let data = context.data, context.bitsPerPixel == 32, context.bitsPerComponent == 8,
           context.bitmapInfo.rawValue == CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue,
           context.colorSpace?.name == CGColorSpace.sRGB, context.ctm.b == 0, context.ctm.c == 0 {
            // The tile in the bitmap's pixels (y up, rows stored top first),
            // cut to the bitmap and its clip.
            let inLayer = flipped ? display : CGRect(x: display.minX, y: bounds.height - display.maxY,
                                                     width: display.width, height: display.height)
            let device = inLayer.applying(context.ctm)
            let aligned = [device.minX, device.minY, device.maxX, device.maxY].allSatisfy { abs($0 - $0.rounded()) < 0.01 }
            if aligned {
                let device = CGRect(x: device.minX.rounded(), y: device.minY.rounded(),
                                    width: device.width.rounded(), height: device.height.rounded())
                let shown = device
                    .intersection(CGRect(x: 0, y: 0, width: context.width, height: context.height))
                    .intersection(context.boundingBoxOfClipPath.applying(context.ctm).integral)
                guard !shown.isNull, !shown.isEmpty else { return }
                let part = HayroDocument.Tile(pageIndex: pageIndex, scale: scale,
                                              origin: CGPoint(x: pixels.minX + shown.minX - device.minX,
                                                              y: pixels.minY + device.maxY - shown.maxY),
                                              width: Int(shown.width), height: Int(shown.height), night: night)
                let row = context.height - Int(shown.maxY)
                let target = HayroDocument.TileTarget(data: data + row * context.bytesPerRow + Int(shown.minX) * 4,
                                                      bytesPerRow: context.bytesPerRow)
                if document.renderTile(part, into: target) {
                    drawing.withLock { $0.inPlace += 1 }
                    Self.allDrawn.withLock { $0.inPlace += 1 }
                }
                return
            }
        }
        guard let image = document.renderTile(tile) else { return }
        context.saveGState()
        if flipped {
            // `draw(_:in:)` puts the image's first row at the rect's maxY.
            context.translateBy(x: 0, y: display.minY + display.maxY)
            context.scaleBy(x: 1, y: -1)
            context.draw(image, in: display)
        } else {
            context.draw(image, in: CGRect(x: display.minX, y: bounds.height - display.maxY,
                                           width: display.width, height: display.height))
        }
        context.restoreGState()
    }
}
