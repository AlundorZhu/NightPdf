//
//  TiledPageLayer.swift
//  NightPdf
//

import QuartzCore

/// One page's content, drawn in tiles by hayro as Core Animation asks for
/// them, at the level of detail the zoom needs.
///
/// Immutable: a change of page colors or render base replaces the layer, so a
/// tile in flight never mixes two settings. Its bounds are the page's display
/// size in points; `contentsScale` is the render base (backing scale × fit ×
/// 1.01, see `PageLayer.renderScale`), so level 0 is drawn at the fit zoom and
/// each level up doubles it.
nonisolated final class TiledPageLayer: CATiledLayer {
    let document: HayroDocument?
    let pageIndex: Int
    let night: Bool

    /// Tiles in device pixels.
    static let tileSide: CGFloat = 1024

    override class func fadeDuration() -> CFTimeInterval { 0.1 }

    init(document: HayroDocument, pageIndex: Int, night: Bool) {
        self.document = document
        self.pageIndex = pageIndex
        self.night = night
        super.init()
        tileSize = CGSize(width: Self.tileSide, height: Self.tileSide)
        // 1/16 … 16 × the render base: every zoom the views allow (1/10 …
        // 12 × fit) has a level at or above it, so tiles are never upsampled.
        levelsOfDetail = 9
        levelsOfDetailBias = 4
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
        super.init(layer: layer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Runs on Core Animation's drawing threads and blocks there until the
    /// executor has rendered the tile.
    override func draw(in context: CGContext) {
        guard let document else { return }
        let clip = context.boundingBoxOfClipPath.intersection(bounds)
        guard !clip.isNull, !clip.isEmpty else { return }
        // Device pixels per layer point: the level of detail × contentsScale.
        let scale = hypot(context.ctm.a, context.ctm.b)
        guard scale.isFinite, scale > 0 else { return }
        // Page display space is y-down. The layer's space is y-down when the
        // context flips it (iOS, flipped Mac hosts), y-up otherwise.
        let flipped = context.ctm.d < 0
        let top = flipped ? clip.minY : bounds.height - clip.maxY
        let pixels = CGRect(x: clip.minX * scale, y: top * scale,
                            width: clip.width * scale, height: clip.height * scale).integral
        let tile = HayroDocument.Tile(pageIndex: pageIndex, scale: scale, origin: pixels.origin,
                                      width: Int(pixels.width), height: Int(pixels.height), night: night)
        guard let image = document.renderTile(tile) else { return }   // the paper shows instead

        // Exactly the rendered pixels, back in points: not `clip`, which
        // `.integral` may have grown, and drawing into it would rescale the
        // image (blurry, shifted partial tiles at the page's edges).
        let display = CGRect(x: pixels.minX / scale, y: pixels.minY / scale,
                             width: pixels.width / scale, height: pixels.height / scale)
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
