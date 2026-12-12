//
//  PageGeometry.swift
//  NightPdf
//

import CoreGraphics

/// Where a page's content lands on screen.
///
/// "User space" is PDF page space: unrotated, y up, absolute (as PDFKit's
/// `PDFPage`). "Display space" is points with the origin at the top left of
/// the crop box, y down, `/Rotate` applied: the page as the reader sees it.
nonisolated struct PageGeometry: Equatable, Sendable {
    /// The crop box intersected with the media box, in user space.
    let cropBox: CGRect
    /// 0, 90, 180 or 270.
    let rotation: Int
    /// Display size in points (width and height swapped for 90 and 270).
    let size: CGSize
    let toDisplay: CGAffineTransform
    let fromDisplay: CGAffineTransform

    /// Values as the Rust core reports them (`npc_page_info`).
    init(cropBox: CGRect, rotation: Int, size: CGSize, toDisplay: CGAffineTransform) {
        self.cropBox = cropBox
        self.rotation = rotation
        self.size = size
        self.toDisplay = toDisplay
        fromDisplay = toDisplay.inverted()
    }

    /// The same values hayro computes (`Page::initial_transform(true)` and
    /// `render_dimensions()` in hayro-syntax 0.10), from the intersected crop
    /// box and the raw `/Rotate` value.
    init(cropBox: CGRect, rotation: Int) {
        let crop = cropBox.standardized
        var turn = rotation % 360
        if turn < 0 { turn += 360 }
        if turn % 90 != 0 { turn = 0 }

        // hayro keeps base dimensions as f32 and falls back to A4 for pages
        // without area.
        let nearlyZero = 1 / Float(1 << 12)
        let baseWidth: CGFloat, baseHeight: CGFloat
        if abs(Float(crop.width)) <= nearlyZero || abs(Float(crop.height)) <= nearlyZero {
            baseWidth = CGFloat(Float(210 * 72 / 25.4))
            baseHeight = CGFloat(Float(297 * 72 / 25.4))
        } else {
            baseWidth = CGFloat(Float(max(crop.width, 1)))
            baseHeight = CGFloat(Float(max(crop.height, 1)))
        }
        let quarter = turn == 90 || turn == 270
        let width = quarter ? baseHeight : baseWidth
        let height = quarter ? baseWidth : baseHeight

        // User space → crop origin at (0, 0) → y down.
        let upright = CGAffineTransform(translationX: -crop.minX, y: -crop.minY)
            .concatenating(CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: baseHeight))
        let rotate: CGAffineTransform
        switch turn {
        case 90: rotate = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: width, ty: 0)
        case 180: rotate = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: width, ty: height)
        case 270: rotate = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: height)
        default: rotate = .identity
        }
        self.init(cropBox: crop, rotation: turn, size: CGSize(width: width, height: height),
                  toDisplay: upright.concatenating(rotate))
    }
}
