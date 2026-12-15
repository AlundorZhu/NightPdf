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

    init(_ quad: NightPdfCore.Quad) {
        self.init(p0: CGPoint(x: quad.x0, y: quad.y0), p1: CGPoint(x: quad.x1, y: quad.y1),
                  p2: CGPoint(x: quad.x2, y: quad.y2), p3: CGPoint(x: quad.x3, y: quad.y3))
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

    init(_ link: NightPdfCore.Link) {
        rect = CGRect(link.rect)
        quads = link.quads.map(Quad.init)
        action = LinkAction(link.action)
    }
}

nonisolated extension LinkAction {
    init(_ action: NightPdfCore.Action) {
        switch action {
        case .goTo(let destination):
            self = .goTo(PageDestination(destination))
        case .uri(let uri):
            let text = uri.trimmingCharacters(in: .whitespacesAndNewlines)
            self = URL(string: text).map(LinkAction.url) ?? .unsupported
        case .named(.next): self = .named(.next)
        case .named(.previous): self = .named(.previous)
        case .named(.first): self = .named(.first)
        case .named(.last): self = .named(.last)
        case .unsupported: self = .unsupported
        }
    }
}

nonisolated extension PageDestination {
    init(_ destination: NightPdfCore.Destination) {
        self.init(pageIndex: Int(destination.page), left: destination.left.map { CGFloat($0) },
                  top: destination.top.map { CGFloat($0) })
    }
}
