//
//  PrintPagesView+macOS.swift
//  NightPdf
//

#if os(macOS)
import AppKit

/// Printing on the Mac: the file's own pages, drawn by CoreGraphics in their
/// original colors, from a sheet on the reader's window.
///
/// Placeholder: printing does nothing until the macOS view phase (N3) adds
/// `PrintPagesView` behind this entry point.
enum MacPrinting {
    static func print(data: Data, jobName: String, window: NSWindow?) {
    }
}
#endif
