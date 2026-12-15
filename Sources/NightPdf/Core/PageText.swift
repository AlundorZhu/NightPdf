//
//  PageText.swift
//  NightPdf
//

import CoreGraphics
import Foundation
import os
internal import NightPdfCore

/// One page's text, as the Rust core extracted it: the string in reading
/// order, and queries for where its characters sit. Immutable, so every
/// method may run on any thread. Offsets and ranges are UTF-16, as in
/// `NSString`; points and quads are in PDF user space.
nonisolated final class PageText: @unchecked Sendable {
    let pageIndex: Int
    private let core: NightPdfCore.PageText
    private let copied = OSAllocatedUnfairLock<NSString?>(uncheckedState: nil)

    init(_ core: NightPdfCore.PageText, pageIndex: Int) {
        self.core = core
        self.pageIndex = pageIndex
    }

    var string: NSString {
        copied.withLockUnchecked { copied in
            if let copied { return copied }
            let units = Array(core.string().utf16)
            let string = NSString(characters: units, length: units.count)
            copied = string
            return string
        }
    }

    /// Bounding rectangles of the range, one per line it touches.
    func lineRects(for range: NSRange) -> [CGRect] {
        guard let (start, end) = clamped(range), start < end else { return [] }
        return core.lineRects(start: start, end: end).map(CGRect.init)
    }

    /// One quad per line the range touches; rotated for rotated text.
    func quads(for range: NSRange) -> [Quad] {
        guard let (start, end) = clamped(range), start < end else { return [] }
        return core.quads(start: start, end: end).map(Quad.init)
    }

    /// The caret offset for a point: before or after the character under it,
    /// whichever half the point is in. With `nearest`, the closest character
    /// when none is under the point; nil only for a page without text.
    func offset(at point: CGPoint, nearest: Bool) -> Int? {
        guard point.x.isFinite, point.y.isFinite else { return nil }
        return core.hit(x: Double(point.x), y: Double(point.y), nearest: nearest).map(Int.init)
    }

    /// The word at an offset; a space or punctuation mark is a word of its own.
    func wordRange(at offset: Int) -> NSRange {
        Self.range(core.word(offset: clamped(offset)))
    }

    /// The line at an offset, without its line break.
    func lineRange(at offset: Int) -> NSRange {
        Self.range(core.line(offset: clamped(offset)))
    }

    /// The text under a link: from the first to the last visible character
    /// (line breaks aside) whose box's centre is on the link. Nil when none is.
    func range(under link: PageLink) -> NSRange? {
        let rect = NightPdfCore.Rect(x0: Double(link.rect.minX), y0: Double(link.rect.minY),
                                     x1: Double(link.rect.maxX), y1: Double(link.rect.maxY))
        let quads = link.quads.map { quad in
            NightPdfCore.Quad(x0: Double(quad.p0.x), y0: Double(quad.p0.y), x1: Double(quad.p1.x), y1: Double(quad.p1.y),
                              x2: Double(quad.p2.x), y2: Double(quad.p2.y), x3: Double(quad.p3.x), y3: Double(quad.p3.y))
        }
        return core.rangeUnder(rect: rect, quads: quads).map(Self.range)
    }

    private func clamped(_ offset: Int) -> UInt32 {
        UInt32(clamping: offset)
    }

    private func clamped(_ range: NSRange) -> (UInt32, UInt32)? {
        guard range.location != NSNotFound else { return nil }
        return (clamped(range.location), clamped(range.location + max(range.length, 0)))
    }

    private static func range(_ range: NightPdfCore.TextRange) -> NSRange {
        NSRange(location: Int(range.start), length: Int(range.end) - Int(range.start))
    }
}
