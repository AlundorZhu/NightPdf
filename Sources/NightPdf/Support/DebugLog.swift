//
//  DebugLog.swift
//  NightPdf
//

import Foundation
import os

/// Logging for debugging on a device, in Debug builds only. Messages show in
/// Xcode's console, or in Console.app filtered to subsystem `com.alundor.NightPdf`.
///
/// In Release the functions are empty, and because messages are autoclosures
/// they're never built, so neither the logging nor its text ends up in the app.
/// The one exception is errors from the Rust core (`hayro(level:_:)`).
nonisolated enum DebugLog {
    #if DEBUG
    private static let knockLogger = Logger(subsystem: "com.alundor.NightPdf", category: "Knock")
    private static let scrollLogger = Logger(subsystem: "com.alundor.NightPdf", category: "Scroll")

    static func knock(_ message: @autoclosure () -> String) {
        let text = message()
        knockLogger.notice("\(text, privacy: .public)")
    }

    static func scroll(_ message: @autoclosure () -> String) {
        let text = message()
        scrollLogger.notice("\(text, privacy: .public)")
    }
    #else
    @inline(__always) static func knock(_ message: @autoclosure () -> String) {}
    @inline(__always) static func scroll(_ message: @autoclosure () -> String) {}
    #endif

    private static let hayroLogger = Logger(subsystem: "com.alundor.NightPdf", category: "hayro")

    /// Messages from the Rust core (level 0 debug, 1 info, 2 error). Errors,
    /// such as a caught panic, are logged in Release too.
    static func hayro(level: Int, _ message: @autoclosure () -> String) {
        if level >= 2 {
            let text = message()
            hayroLogger.error("\(text, privacy: .public)")
            return
        }
        #if DEBUG
        let text = message()
        if level == 1 {
            hayroLogger.notice("\(text, privacy: .public)")
        } else {
            hayroLogger.debug("\(text, privacy: .public)")
        }
        #endif
    }

    static func g(_ value: Double) -> String {
        "\(value.formatted(.number.precision(.fractionLength(3)))) g"
    }

    static func ms(_ seconds: Double) -> String {
        seconds > 10 ? "—" : "\(Int((seconds * 1000).rounded())) ms"
    }
}
