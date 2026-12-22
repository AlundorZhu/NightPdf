//
//  SearchHighlights.swift
//  NightPdf
//

internal import NightPdfCore

/// The search matches the document view shows. The view turns them into shapes only for the pages it
/// has on screen, once their text is loaded.
///
/// Equality compares `version` only: the search bumps it on every change.
struct SearchHighlights: Equatable {
    var version = 0
    /// Has the matches; nil while there are none.
    var search: Search?
    /// The selected match.
    var current: SearchMatch?

    static func == (lhs: SearchHighlights, rhs: SearchHighlights) -> Bool {
        lhs.version == rhs.version
    }
}
