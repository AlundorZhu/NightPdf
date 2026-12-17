//
//  PageLayer.swift
//  NightPdf
//

import QuartzCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// One page on screen, on both platforms: the paper (white, or dark gray for
/// night pages) with a shadow on light pages, the tiled content, and the
/// search and selection shapes above it.
///
/// Its bounds are the page's display size in document points; the document
/// view frames it with the layout and zooms it with the rest of the
/// document. Recycled from page to page by the document view.
nonisolated final class PageLayer: CALayer {
    private(set) var document: HayroDocument?
    private(set) var pageIndex = 0
    private(set) var isNight = false
    /// The tiles' `contentsScale`: backing scale × render zoom.
    private(set) var renderScale: CGFloat = 1
    private(set) var tiles: TiledPageLayer?
    /// Where the tiles' top-left corner sits in this layer: on the device
    /// pixel nearest the page's corner (`alignTiles`).
    private var tileOrigin: CGPoint = .zero
    /// Tiles being replaced (`refreshTiles`), under the new ones until those
    /// are drawn, in a layer clipping them to what was on screen.
    private var retiring: (clip: CALayer, tiles: TiledPageLayer)?
    /// Search matches, and the selected one, above the tiles.
    let matches = CAShapeLayer()
    let current = CAShapeLayer()
    /// The text selection: the Mac's, and on iOS a band under the system's
    /// own highlight on dark pages, where that alone is faint.
    let selection = CAShapeLayer()

    /// Dark pages' paper: what the night transform makes of white.
    static let nightPaper = CGColor(srgbRed: 25 / 255, green: 25 / 255, blue: 25 / 255, alpha: 1)
    static let lightPaper = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
    /// Translucent, so the text under a highlight stays readable on light
    /// and dark pages.
    static let matchColor = PlatformColor.systemYellow.withAlphaComponent(0.3).cgColor
    static let currentColor = PlatformColor.systemOrange.withAlphaComponent(0.55).cgColor
    /// Highlights reach this far past the text, in page points.
    static let highlightOutset: CGFloat = 1
    static let highlightRadius: CGFloat = 1.5

    /// The tiles' render base for a zoom (the fit, or the one the reader
    /// chose): level 0 is drawn at that zoom's device pixels, one tile pixel
    /// to one screen pixel (there is no level above it to take instead).
    static func renderScale(backing: CGFloat, zoom: CGFloat) -> CGFloat {
        backing * zoom
    }

    init(document: HayroDocument, pageIndex: Int, night: Bool, renderScale: CGFloat) {
        super.init()
        anchorPoint = .zero
        shadowColor = CGColor(gray: 0, alpha: 1)
        shadowRadius = 3
        shadowOffset = CGSize(width: 0, height: 1)
        for shape in [matches, current, selection] {
            shape.anchorPoint = .zero
            shape.zPosition = 1
            addSublayer(shape)
        }
        matches.fillColor = Self.matchColor
        current.fillColor = Self.currentColor
        #if os(macOS)
        selection.fillColor = NSColor.selectedTextBackgroundColor.withAlphaComponent(0.45).cgColor
        #endif
        show(document: document, pageIndex: pageIndex, night: night, renderScale: renderScale)
    }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Nothing about a page layer animates implicitly: frames follow the
    /// layout, colors and shapes change at once.
    override func action(forKey event: String) -> (any CAAction)? { nil }

    /// Shows another page (or the same one afresh): new tiles, no shapes.
    func show(document: HayroDocument, pageIndex: Int, night: Bool, renderScale: CGFloat) {
        self.document = document
        self.pageIndex = pageIndex
        self.renderScale = renderScale
        isNight = night
        let size = document.pages.indices.contains(pageIndex) ? document.pages[pageIndex].size : .zero
        withoutAnimation {
            bounds = CGRect(origin: .zero, size: size)
            for shape in [matches, current, selection] {
                shape.frame = bounds
                shape.path = nil
            }
            applyPaper()
            replaceTiles()
        }
    }

    /// Off screen, kept for reuse: lets go of the tiles and the document
    /// until `show` gives it a page again.
    func clear() {
        withoutAnimation {
            discardTiles()
            for shape in [matches, current, selection] {
                shape.path = nil
            }
        }
        document = nil
    }

    /// The bytes of the tiles this page holds.
    var tileBytes: Int {
        (tiles?.drawnBytes ?? 0) + (retiring?.tiles.drawnBytes ?? 0)
    }

    var isRefreshingTiles: Bool {
        retiring != nil
    }

    /// The tiles being replaced, and the part of the page they still show.
    var retiringTiles: (tiles: TiledPageLayer, shown: CGRect)? {
        retiring.map { ($0.tiles, $0.clip.frame) }
    }

    /// Off screen: drops the tiles, drawn again when the page comes back.
    func dropTiles() {
        withoutAnimation { replaceTiles() }
    }

    /// On screen: starts over with empty tiles (at `renderScale`, if given),
    /// which Core Animation draws over the old ones; those stay until the new
    /// ones are drawn (`finishRefreshingTiles`), so nothing blinks. The old
    /// ones are clipped to `shown` (in this layer's points), the part on
    /// screen, so Core Animation asks them for no more tiles as the view
    /// moves on (a tile costs its memory even if nothing draws it).
    /// During a refresh the tiles being drawn replace the old ones under the
    /// new ones only if they show at least as much of `shown`; otherwise they
    /// start over. A page never holds more than two sets of tiles, however
    /// far the zoom moves before tiles land.
    func refreshTiles(showing shown: CGRect, renderScale scale: CGFloat? = nil) {
        let shown = shown.intersection(bounds)
        guard let old = tiles, !shown.isNull, !shown.isEmpty else { return }
        if let scale, scale.isFinite, scale > 0 { renderScale = scale }
        if let retiring {
            func area(_ rects: [CGRect]) -> CGFloat { rects.reduce(0) { $0 + $1.width * $1.height } }
            let kept = shown.intersection(retiring.clip.frame)
            let keptShows = kept.isNull ? 0 : area([kept]) - area(retiring.tiles.missing(in: kept, deviceScale: nil))
            guard area([shown]) - area(old.missing(in: shown, deviceScale: nil)) >= keptShows else {
                withoutAnimation {
                    Self.discard(old)
                    addTiles(above: retiring.clip)
                }
                return
            }
            dropRetiringTiles()
        }
        withoutAnimation {
            let clip = CALayer()
            clip.anchorPoint = .zero
            clip.frame = shown
            clip.masksToBounds = true
            insertSublayer(clip, above: old)
            clip.addSublayer(old)
            old.position = CGPoint(x: old.position.x - shown.minX, y: old.position.y - shown.minY)
            addTiles(above: clip)
            retiring = (clip, old)
        }
    }

    /// Removes the old tiles of a refresh once the new ones cover what they
    /// still show of `shown` (in this layer's points, the part on screen) at
    /// the sharpness of `deviceScale`: until then the old ones show where the
    /// new ones have nothing yet (the document view drops them,
    /// `dropRetiringTiles`, once no more is coming). Whether no refresh is
    /// left.
    func finishRefreshingTiles(showing shown: CGRect, deviceScale: CGFloat) -> Bool {
        guard let retiring else { return true }
        let kept = shown.intersection(retiring.clip.frame)
        if !kept.isNull, !kept.isEmpty, let tiles, !tiles.missing(in: kept, deviceScale: deviceScale).isEmpty {
            return false
        }
        dropRetiringTiles()
        return true
    }

    /// Lets go of the old tiles of a refresh now, drawn or not.
    func dropRetiringTiles() {
        guard let retiring else { return }
        withoutAnimation {
            Self.discard(retiring.tiles)
            retiring.clip.removeFromSuperlayer()
        }
        self.retiring = nil
    }

    /// Light or dark page colors. The tiles are replaced, never redrawn, so
    /// a tile in flight can't come out in the old colors.
    func setNight(_ night: Bool) {
        guard night != isNight else { return }
        isNight = night
        withoutAnimation {
            applyPaper()
            replaceTiles()
        }
    }

    func setRenderScale(_ scale: CGFloat) {
        guard scale.isFinite, scale > 0, scale != renderScale else { return }
        renderScale = scale
        withoutAnimation { replaceTiles() }
    }

    /// Moves the tiles by `origin` (in this layer's points, under half a
    /// device pixel each way), so they start on a whole device pixel: with
    /// their size whole pixels too, Core Animation shows level 0 at the zoom
    /// pixel for pixel, neither resampled nor shifted.
    func alignTiles(_ origin: CGPoint) {
        guard origin != tileOrigin else { return }
        tileOrigin = origin
        withoutAnimation { tiles?.position = origin }
    }

    /// Search matches as quads in the page's user space (one per line).
    func setHighlights(_ matches: [Quad], current: [Quad]) {
        withoutAnimation {
            self.matches.path = path(matches, outset: Self.highlightOutset, radius: Self.highlightRadius)
            self.current.path = path(current, outset: Self.highlightOutset, radius: Self.highlightRadius)
        }
    }

    /// The selected text as quads in user space; empty for none.
    func setSelection(_ quads: [Quad]) {
        withoutAnimation { selection.path = path(quads, outset: 0, radius: 0) }
    }

    /// A user-space point on this page, in the layer's (display) space.
    func displayPoint(_ user: CGPoint) -> CGPoint {
        guard let geometry else { return user }
        return user.applying(geometry.toDisplay)
    }

    // MARK: - Private

    private var geometry: PageGeometry? {
        guard let document, document.pages.indices.contains(pageIndex) else { return nil }
        return document.pages[pageIndex]
    }

    private func applyPaper() {
        backgroundColor = isNight ? Self.nightPaper : Self.lightPaper
        // Dark pages sit on a black canvas; a shadow there only adds a halo.
        shadowOpacity = isNight ? 0 : 0.25
        shadowPath = isNight ? nil : CGPath(rect: bounds, transform: nil)
        #if os(iOS)
        selection.fillColor = isNight ? Self.nightSelectionColor : nil
        #endif
    }

    #if os(iOS)
    /// The tint's dark-mode blue: on dark paper the system's highlight (the
    /// tint at about 20 %) is a dim navy; this band makes it a clear blue.
    static let nightSelectionColor = UIColor.tintColor
        .resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark)).withAlphaComponent(0.4).cgColor
    #endif

    private func replaceTiles() {
        discardTiles()
        addTiles(above: nil)
    }

    private func discardTiles() {
        Self.discard(tiles)
        dropRetiringTiles()
        tiles = nil
    }

    /// Takes tiles off the page and frees them at once: a tiled layer that
    /// is only removed leaves its tiles with Core Animation for an unbounded
    /// while (probe, 6K window: three removed layers still held 234 MB
    /// seconds later; with `contents` cleared first, nothing).
    private static func discard(_ tiles: TiledPageLayer?) {
        tiles?.discard()
        tiles?.contents = nil
        tiles?.removeFromSuperlayer()
    }

    private func addTiles(above old: CALayer?) {
        guard let document else { return }
        let tiles = TiledPageLayer(document: document, pageIndex: pageIndex, night: isNight)
        let scale = min(renderScale, TiledPageLayer.maxScale)
        tiles.contentsScale = scale
        // Whole pixels of level 0 both ways, at the scale it is drawn at.
        tiles.frame = CGRect(origin: tileOrigin, size: CGSize(width: (bounds.width * scale).rounded() / scale,
                                                              height: (bounds.height * scale).rounded() / scale))
        if let old {
            insertSublayer(tiles, above: old)
        } else {
            insertSublayer(tiles, at: 0)
        }
        for shape in [matches, current, selection] {
            shape.contentsScale = renderScale
        }
        self.tiles = tiles
    }

    /// Rounded rectangles around quads that are upright on screen (text in
    /// any page rotation); a quad turned some other way becomes a polygon.
    private func path(_ quads: [Quad], outset: CGFloat, radius: CGFloat) -> CGPath? {
        guard !quads.isEmpty, let geometry else { return nil }
        let path = CGMutablePath()
        for quad in quads {
            let corners = [quad.p0, quad.p1, quad.p2, quad.p3].map { $0.applying(geometry.toDisplay) }
            guard corners.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { continue }
            let xs = corners.map(\.x), ys = corners.map(\.y)
            let box = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
            let upright = corners.allSatisfy { corner in
                (abs(corner.x - box.minX) < 0.01 || abs(corner.x - box.maxX) < 0.01)
                    && (abs(corner.y - box.minY) < 0.01 || abs(corner.y - box.maxY) < 0.01)
            }
            if upright {
                let rect = box.insetBy(dx: -outset, dy: -outset)
                let r = min(radius, rect.width / 2, rect.height / 2)
                path.addRoundedRect(in: rect, cornerWidth: r, cornerHeight: r)
            } else {
                path.addLines(between: corners)
                path.closeSubpath()
            }
        }
        return path.isEmpty ? nil : path
    }

    private func withoutAnimation(_ changes: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        changes()
        CATransaction.commit()
    }
}
