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
    /// The tiles' `contentsScale`: backing scale × render fit × 1.01.
    private(set) var renderScale: CGFloat = 1
    private(set) var tiles: TiledPageLayer?
    /// Search matches, and the selected one, above the tiles.
    let matches = CAShapeLayer()
    let current = CAShapeLayer()
    /// The Mac's text selection (iOS draws its own, above the page).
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

    /// The tiles' render base for a fit zoom. Core Animation picks the
    /// smallest level of detail at or above the scale it needs, and at exact
    /// equality it sometimes takes the next one (2× oversampled); the 1 %
    /// headroom makes level 0 the one drawn at fit.
    static func renderScale(backing: CGFloat, fit: CGFloat) -> CGFloat {
        backing * fit * 1.01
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
    }

    private func replaceTiles() {
        tiles?.removeFromSuperlayer()
        guard let document else { return }
        let tiles = TiledPageLayer(document: document, pageIndex: pageIndex, night: isNight)
        tiles.contentsScale = renderScale
        tiles.frame = bounds
        insertSublayer(tiles, at: 0)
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
