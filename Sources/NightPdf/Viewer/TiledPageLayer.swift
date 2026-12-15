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
    /// Tests: documents whose next so many tiles come out blank, as a
    /// failed render (or one Core Animation threw away) would.
    static let lostTiles = OSAllocatedUnfairLock(initialState: [ObjectIdentifier: Int]())
    #endif

    /// A tile: its pixels at its level of detail.
    struct Tile: Hashable {
        let pixels: CGRect
        let scale: CGFloat
    }

    /// What this layer has drawn. Core Animation keeps every tile it draws,
    /// at every level, for as long as the layer lives: the page layer
    /// replaces it when that grows past what the screen needs. A tile drawn
    /// again (`redraw`) takes the place of the one before.
    struct Drawing {
        /// The tiles drawn, and their pixels.
        var tiles: Set<Tile> = []
        var pixels = 0
        var inFlight = 0
        var last: CFTimeInterval = 0
        /// The tiles rendered: where (in the layer's points, see `draw`) and
        /// at which level (device pixels per point). A tile hayro couldn't
        /// render shows the paper and isn't one of them.
        var rendered: [Tile: (rect: CGRect, scale: CGFloat)] = [:]
        /// Whether the layer's space is y down, as `draw` last found it.
        var flipped = true
        /// Tiles rendered straight into Core Animation's bitmap.
        var inPlace = 0
        /// Off the page for good (`discard`): tiles Core Animation still
        /// asks for are left empty.
        var isDiscarded = false
    }

    /// Shared with Core Animation's copies, which may be the ones drawing.
    let drawing: OSAllocatedUnfairLock<Drawing>

    /// How often `redraw` asked for parts still missing since the view last
    /// moved, and when it last did (or the layer was made); the document
    /// view's, on the main thread.
    var redrawRequests = 0
    private var redrawnAt = CACurrentMediaTime()
    /// The most times the parts still missing are asked for again: Core
    /// Animation asks a window that draws nothing (hidden, minimised, in the
    /// background) for no tiles, however often.
    static let maxRedrawRequests = 3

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

    /// The parts of `rect` (in the page's display space, y down, in
    /// points) that no tile of the level Core Animation draws for
    /// `deviceScale` (of any level, if nil) covers yet: nothing is on screen
    /// there at that sharpness. Empty once it is all rendered.
    func missing(in rect: CGRect, deviceScale: CGFloat?) -> [CGRect] {
        let rect = rect.intersection(bounds)
        guard !rect.isNull, !rect.isEmpty, deviceScale.map({ $0 > 0 }) ?? true, contentsScale > 0 else { return [] }
        let level = deviceScale.map(levelScale(for:))
        // Rendered rectangles are whole pixels of their level.
        let rendered = drawing.withLock { Array($0.rendered.values) }
            .filter { tile in level.map { abs(tile.scale - $0) <= $0 * 0.01 } ?? true }
            .map { $0.rect.insetBy(dx: -1 / $0.scale, dy: -1 / $0.scale).intersection(rect) }
            .filter { !$0.isNull && !$0.isEmpty }
        // The cells between every rendered rectangle's edges: each is wholly
        // inside or outside each rectangle.
        let xs = Set([rect.minX, rect.maxX] + rendered.flatMap { [$0.minX, $0.maxX] }).sorted()
        let ys = Set([rect.minY, rect.maxY] + rendered.flatMap { [$0.minY, $0.maxY] }).sorted()
        var missing: [CGRect] = []
        for (top, bottom) in zip(ys, ys.dropFirst()) {
            for (left, right) in zip(xs, xs.dropFirst()) {
                let middle = CGPoint(x: (left + right) / 2, y: (top + bottom) / 2)
                guard !rendered.contains(where: { $0.contains(middle) }) else { continue }
                let cell = CGRect(x: left, y: top, width: right - left, height: bottom - top)
                // Joined to the cell before it on the same row.
                if let last = missing.last, last.minY == cell.minY, last.maxX == cell.minX, last.height == cell.height {
                    missing[missing.count - 1] = last.union(cell)
                } else {
                    missing.append(cell)
                }
            }
        }
        return missing
    }

    /// Whether Core Animation has asked this layer for nothing for a while
    /// (since it was made, last drew, or was asked to draw again): 0.2 s,
    /// twice as long after each time it was asked again, up to 0.8 s.
    var isIdle: Bool {
        let now = CACurrentMediaTime()
        let wait = 0.2 * pow(2, CGFloat(min(redrawRequests, 2))), asked = redrawnAt
        return drawing.withLock { $0.inFlight == 0 && now - max($0.last, asked) > wait }
    }

    /// Asks Core Animation again for parts of the page (in display space,
    /// as `missing` gives them): it asks for no tile twice by itself, so one
    /// it never asked for, or whose render failed, stays blank until then.
    func redraw(_ rects: [CGRect]) {
        redrawRequests += 1
        redrawnAt = CACurrentMediaTime()
        let flipped = drawing.withLock { $0.flipped }
        for rect in rects {
            setNeedsDisplay(flipped ? rect : CGRect(x: rect.minX, y: bounds.height - rect.maxY,
                                                    width: rect.width, height: rect.height))
        }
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
        // What Core Animation asked for, in the page's display space.
        let asked = CGRect(x: clip.minX, y: top, width: clip.width, height: clip.height)
        let pixels = CGRect(x: clip.minX * scale, y: top * scaleY,
                            width: clip.width * scale, height: clip.height * scaleY).integral
        let tile = HayroDocument.Tile(pageIndex: pageIndex, scale: scale, origin: pixels.origin,
                                      width: Int(pixels.width), height: Int(pixels.height), night: night)
        // Core Animation keeps the tile whether or not hayro fills it.
        let key = Tile(pixels: pixels, scale: scale)
        drawing.withLock {
            if $0.tiles.insert(key).inserted { $0.pixels += tile.width * tile.height }
            $0.flipped = flipped
        }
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
        let lost = Self.lostTiles.withLock { lost in
            guard let count = lost[ObjectIdentifier(document)], count > 0 else { return false }
            lost[ObjectIdentifier(document)] = count - 1
            return true
        }
        if lost {
            drawing.withLock { $0.rendered[key] = nil }
            return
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
                    drawing.withLock {
                        $0.inPlace += 1
                        $0.rendered[key] = (asked, scale)
                    }
                    Self.allDrawn.withLock { $0.inPlace += 1 }
                } else {
                    drawing.withLock { $0.rendered[key] = nil }
                }
                return
            }
        }
        guard let image = document.renderTile(tile) else {
            drawing.withLock { $0.rendered[key] = nil }
            return
        }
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
        drawing.withLock { $0.rendered[key] = (asked, scale) }
    }
}
