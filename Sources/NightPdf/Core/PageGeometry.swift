//
//  PageGeometry.swift
//  NightPdf
//

import CoreGraphics

/// Where a page's content lands on screen.
///
/// "User space" is PDF page space: unrotated, y up, absolute. "Display
/// space" is points with the origin at the top left of the crop box, y down,
/// `/Rotate` applied: the page as the reader sees it.
nonisolated struct PageGeometry: Equatable, Sendable {
    /// The crop box intersected with the media box, in user space.
    let cropBox: CGRect
    /// 0, 90, 180 or 270.
    let rotation: Int
    /// Display size in points (width and height swapped for 90 and 270).
    let size: CGSize
    let toDisplay: CGAffineTransform
    let fromDisplay: CGAffineTransform

    /// Values computed elsewhere, as given.
    init(cropBox: CGRect, rotation: Int, size: CGSize, toDisplay: CGAffineTransform) {
        self.cropBox = cropBox
        self.rotation = rotation
        self.size = size
        self.toDisplay = toDisplay
        fromDisplay = toDisplay.inverted()
    }
}
