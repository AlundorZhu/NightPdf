//
//  PageLink.swift
//  NightPdf
//

import CoreGraphics
import Foundation
internal import NightPdfCore

/// Four corners in PDF user space: bottom left, bottom right, top right, top
/// left along the text or link direction (so rotated text gives a rotated quad).
nonisolated struct Quad: Equatable, Sendable {
    var p0, p1, p2, p3: CGPoint

    var bounds: CGRect {
        let xs = [p0.x, p1.x, p2.x, p3.x], ys = [p0.y, p1.y, p2.y, p3.y]
        let minX = xs.min()!, minY = ys.min()!
        return CGRect(x: minX, y: minY, width: xs.max()! - minX, height: ys.max()! - minY)
    }

    /// Inside when the point is on the same side of all four edges.
    func contains(_ point: CGPoint) -> Bool {
        let corners = [p0, p1, p2, p3]
        var positive = false, negative = false
        for i in 0..<4 {
            let a = corners[i], b = corners[(i + 1) % 4]
            let cross = (b.x - a.x) * (point.y - a.y) - (b.y - a.y) * (point.x - a.x)
            if cross > 0 { positive = true }
            if cross < 0 { negative = true }
        }
        return positive != negative
    }

    init(p0: CGPoint, p1: CGPoint, p2: CGPoint, p3: CGPoint) {
        self.p0 = p0
        self.p1 = p1
        self.p2 = p2
        self.p3 = p3
    }

    init(_ quad: npc_quad) {
        self.init(p0: CGPoint(x: CGFloat(quad.x0), y: CGFloat(quad.y0)),
                  p1: CGPoint(x: CGFloat(quad.x1), y: CGFloat(quad.y1)),
                  p2: CGPoint(x: CGFloat(quad.x2), y: CGFloat(quad.y2)),
                  p3: CGPoint(x: CGFloat(quad.x3), y: CGFloat(quad.y3)))
    }
}

nonisolated enum NamedAction: Sendable, Equatable {
    case next, previous, first, last
}

nonisolated enum LinkAction: Sendable, Equatable {
    case goTo(PageDestination)
    case url(URL)
    case named(NamedAction)
    /// Another file, a program, JavaScript, a destination that doesn't
    /// resolve, or no action at all. Still a link, so a tap on it does
    /// nothing rather than toggling the bars.
    case unsupported
}

/// A link annotation on a page.
nonisolated struct PageLink: Sendable, Equatable {
    /// The annotation's rectangle in user space.
    let rect: CGRect
    /// The areas that react when the annotation has `/QuadPoints`; empty
    /// when the whole rectangle does.
    let quads: [Quad]
    let action: LinkAction

    /// Whether a user-space point is on the link, `slop` points around it.
    func contains(_ point: CGPoint, slop: CGFloat = 0) -> Bool {
        guard rect.insetBy(dx: -slop, dy: -slop).contains(point) else { return false }
        guard !quads.isEmpty else { return true }
        return quads.contains { quad in
            quad.contains(point) || (slop > 0 && quad.bounds.insetBy(dx: -slop, dy: -slop).contains(point))
        }
    }

    /// Copies one link out of an `npc_links` result.
    init(_ link: npc_link, in links: npc_links) {
        rect = CGRect(rect: link.rect)
        if link.quad_count > 0, let quads = links.quads,
           UInt64(link.quad_first) + UInt64(link.quad_count) <= UInt64(links.quad_count) {
            self.quads = (0..<Int(link.quad_count)).map { Quad(quads[Int(link.quad_first) + $0]) }
        } else {
            quads = []
        }
        action = LinkAction(link.action, strings: links.strings, length: links.strings_len)
    }
}

nonisolated extension LinkAction {
    /// Decodes an action; `strings` is the result's string table.
    init(_ action: npc_action, strings: UnsafePointer<UInt8>?, length: UInt32) {
        switch Int(action.kind) {
        case NPC_ACTION_GOTO:
            if let destination = PageDestination(action.dest) {
                self = .goTo(destination)
            } else {
                self = .unsupported
            }
        case NPC_ACTION_URI:
            let end = UInt64(action.str_off) + UInt64(action.str_len)
            guard let strings, end <= UInt64(length) else {
                self = .unsupported
                return
            }
            let bytes = UnsafeBufferPointer(start: strings + Int(action.str_off), count: Int(action.str_len))
            let text = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            self = URL(string: text).map(LinkAction.url) ?? .unsupported
        case NPC_ACTION_NAMED:
            switch Int(action.named) {
            case NPC_NAMED_NEXT: self = .named(.next)
            case NPC_NAMED_PREV: self = .named(.previous)
            case NPC_NAMED_FIRST: self = .named(.first)
            case NPC_NAMED_LAST: self = .named(.last)
            default: self = .unsupported
            }
        default:
            self = .unsupported
        }
    }
}

nonisolated extension PageDestination {
    /// nil for an unresolved destination (no page).
    init?(_ dest: npc_dest) {
        guard dest.page >= 0 else { return nil }
        let flags = UInt32(dest.flags)
        let left = flags & NPC_DEST_HAS_LEFT != 0 && dest.left.isFinite ? CGFloat(dest.left) : nil
        let top = flags & NPC_DEST_HAS_TOP != 0 && dest.top.isFinite ? CGFloat(dest.top) : nil
        self.init(pageIndex: Int(dest.page), left: left, top: top)
    }
}

nonisolated extension CGRect {
    init(rect: npc_rect) {
        self.init(x: CGFloat(rect.x0), y: CGFloat(rect.y0),
                  width: CGFloat(rect.x1 - rect.x0), height: CGFloat(rect.y1 - rect.y0))
    }
}
