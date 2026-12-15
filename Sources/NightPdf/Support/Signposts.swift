//
//  Signposts.swift
//  NightPdf
//

import os

/// Intervals for Instruments and the performance tests (Tests/NightPdfUITests/PerformanceTests).
///
/// - "Open Document": from reading the file until the first tile or thumbnail
///   is rendered. Within it, "Load Document" (parsing, with the outline and its
///   pages) and "Build Outline" (the reader's copy of it).
/// - "Show Contents": from tapping Contents until the sheet appears.
/// - "Render Thumbnail": one page in the Pages grid, from asking for it
///   until its image is ready (waiting for a thread of the core included).
/// - "Search": from submitting a search until every page has been searched.
/// - "Selection Text" (iOS): a press or a copy waiting on the main thread for
///   a page's text that wasn't loaded yet.
///
/// `begin`/`end` are for intervals that start and finish in different places;
/// the rest use `signposter.withIntervalSignpost` directly.
nonisolated enum Signposts {
    static let signposter = OSSignposter(subsystem: "com.alundor.NightPdf", category: "Performance")

    private static let open = OSAllocatedUnfairLock<[String: OSSignpostIntervalState]>(initialState: [:])

    static func begin(_ name: StaticString) {
        let state = signposter.beginInterval(name)
        open.withLock { $0[name.description] = state }
    }

    /// Ends the interval if one is running; later calls do nothing.
    static func end(_ name: StaticString) {
        guard let state = open.withLock({ $0.removeValue(forKey: name.description) }) else { return }
        signposter.endInterval(name, state)
    }
}
