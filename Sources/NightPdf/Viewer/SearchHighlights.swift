//
//  SearchHighlights.swift
//  NightPdf
//

import Foundation

/// The search matches the document view shows, as ranges of each page's
/// text. The view turns them into shapes only for the pages it has on screen,
/// once their text is loaded.
///
/// Equality compares `version` only: the search bumps it on every change, so
/// SwiftUI updates don't compare thousands of ranges.
nonisolated struct SearchHighlights: Equatable, Sendable {
    var version = 0
    /// Every match, by page index.
    var ranges: [Int: [NSRange]] = [:]
    /// The selected match.
    var current: (page: Int, range: NSRange)?

    static func == (lhs: SearchHighlights, rhs: SearchHighlights) -> Bool {
        lhs.version == rhs.version
    }

    /// The page's matches, and the selected one if it is on that page.
    func ranges(onPage page: Int) -> (matches: [NSRange], current: NSRange?) {
        (ranges[page] ?? [], current?.page == page ? current?.range : nil)
    }

    var isEmpty: Bool {
        ranges.isEmpty && current == nil
    }
}
