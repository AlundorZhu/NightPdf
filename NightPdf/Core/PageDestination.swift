//
//  PageDestination.swift
//  NightPdf
//

import CoreGraphics

/// A spot in the document: a page and, optionally, a point on it in PDF user
/// space (unrotated, y up). nil means "unspecified": a jump then keeps that
/// axis where the page starts (left edge, top of the page).
nonisolated struct PageDestination: Equatable, Hashable, Sendable {
    var pageIndex: Int
    var left: CGFloat?
    var top: CGFloat?

    init(pageIndex: Int, left: CGFloat? = nil, top: CGFloat? = nil) {
        self.pageIndex = pageIndex
        self.left = left
        self.top = top
    }
}
