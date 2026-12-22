//
//  Signposts.swift
//  NightPdf
//

import os

/// Intervals for Instruments.
///
/// - "Open Document": from reading the file until the first tile is rendered.
///   Within it, "Load Document" (parsing, with the outline and its pages).
/// - "Search": from submitting a search until every page has been searched.
///
/// `begin`/`end` are for intervals that start and finish in different places;
/// the rest use `signposter.withIntervalSignpost` directly.
enum Signposts {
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
