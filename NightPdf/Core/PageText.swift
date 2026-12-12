//
//  PageText.swift
//  NightPdf
//

import CoreGraphics
import Foundation
internal import NightPdfCore

/// One page's text, as the Rust core extracted it: the string PDFKit's
/// `PDFPage.string` would give, and where each character sits. Immutable, so
/// every method may run on any thread. Offsets and ranges are UTF-16, as in
/// `NSString`; points and quads are in PDF user space.
nonisolated final class PageText: @unchecked Sendable {
    let pageIndex: Int
    let string: NSString
    private let handle: OpaquePointer   // npc_text

    /// Takes ownership of `handle`.
    init(handle: OpaquePointer, pageIndex: Int) {
        self.handle = handle
        self.pageIndex = pageIndex
        var length: UInt32 = 0
        if let units = npc_text_utf16(handle, &length), length > 0 {
            string = NSString(characters: units, length: Int(length))
        } else {
            string = ""
        }
    }

    deinit {
        npc_text_free(handle)
    }

    /// One per character, plus the spaces and line breaks the extraction
    /// inserted. Read in place from the Rust result, without copying.
    var items: Items {
        var count: UInt32 = 0
        let base = npc_text_items(handle, &count)
        return Items(owner: self, base: base, count: base == nil ? 0 : Int(count))
    }

    /// Bounding rectangles of the range, one per line it touches.
    func lineRects(for range: NSRange) -> [CGRect] {
        quads(for: range).map(\.bounds)
    }

    /// One quad per line the range touches; rotated for rotated text.
    func quads(for range: NSRange) -> [Quad] {
        guard let (start, end) = clamped(range), start < end else { return [] }
        let count = npc_text_rects(handle, start, end, nil, 0)
        guard count > 0 else { return [] }
        var quads = [npc_quad](repeating: npc_quad(), count: Int(count))
        let written = npc_text_rects(handle, start, end, &quads, count)
        return quads.prefix(Int(min(written, count))).map(Quad.init)
    }

    /// The caret offset for a point: before or after the character under it,
    /// whichever half the point is in. With `nearest`, the closest character
    /// when none is under the point; nil only for a page without text.
    func offset(at point: CGPoint, nearest: Bool) -> Int? {
        guard point.x.isFinite, point.y.isFinite else { return nil }
        var offset: UInt32 = 0
        let flags = nearest ? NPC_HIT_NEAREST : 0
        guard npc_text_hit(handle, Float(point.x), Float(point.y), flags, &offset) == NPC_OK else { return nil }
        return Int(offset)
    }

    /// The word at an offset; a space or punctuation mark is a word of its own.
    func wordRange(at offset: Int) -> NSRange {
        var start: UInt32 = 0, end: UInt32 = 0
        npc_text_word(handle, clamped(offset), &start, &end)
        return NSRange(location: Int(start), length: Int(end) - Int(start))
    }

    /// The line at an offset, without its line break.
    func lineRange(at offset: Int) -> NSRange {
        var start: UInt32 = 0, end: UInt32 = 0
        npc_text_line_range(handle, clamped(offset), &start, &end)
        return NSRange(location: Int(start), length: Int(end) - Int(start))
    }

    private func clamped(_ offset: Int) -> UInt32 {
        UInt32(min(max(offset, 0), string.length))
    }

    private func clamped(_ range: NSRange) -> (UInt32, UInt32)? {
        guard range.location != NSNotFound else { return nil }
        return (clamped(range.location), clamped(range.location + max(range.length, 0)))
    }

    nonisolated struct Item: Equatable, Sendable {
        /// The character's UTF-16 range in `string` (length 2 for a surrogate pair).
        let range: NSRange
        /// Index of its line, in reading order.
        let line: Int
        let quad: Quad
        /// A space the extraction put between words.
        let isSynthetic: Bool
        /// The line break between two lines; its quad has no area.
        let isNewline: Bool
        /// Invisible text, such as a scan's recognised text layer.
        let isInvisible: Bool
    }

    nonisolated struct Items: RandomAccessCollection, @unchecked Sendable {
        fileprivate let owner: PageText   // keeps `base` alive
        fileprivate let base: UnsafePointer<npc_text_item>?
        let count: Int

        var startIndex: Int { 0 }
        var endIndex: Int { count }

        subscript(position: Int) -> Item {
            precondition(position >= 0 && position < count, "PageText item index out of range")
            let item = base![position]
            let flags = UInt32(item.flags)
            return Item(range: NSRange(location: Int(item.utf16_start), length: Int(item.utf16_len)),
                        line: Int(item.line), quad: Quad(item.quad),
                        isSynthetic: flags & NPC_ITEM_SYNTHETIC != 0,
                        isNewline: flags & NPC_ITEM_NEWLINE != 0,
                        isInvisible: flags & NPC_ITEM_INVISIBLE != 0)
        }
    }
}
