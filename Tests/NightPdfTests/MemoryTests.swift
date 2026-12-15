//
//  MemoryTests.swift
//  NightPdfTests
//

import CoreGraphics
import Darwin
import Foundation
import Testing
@testable import NightPdf

/// This process's physical footprint: the number the system's memory
/// limits, Activity Monitor and Xcode's gauge use (not the resident size).
/// On the Mac less the GPU memory the process owns: there the tests draw
/// with a `CARenderer`, whose target and copies of every layer's contents a
/// window's would be the window server's.
nonisolated enum Footprint {
    static var current: Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        #if os(macOS)
        return Int(info.phys_footprint) - Int(info.ledger_tag_graphics_footprint)
        #else
        return Int(info.phys_footprint)
        #endif
    }

    /// Once the allocator has given back the free memory it keeps for reuse,
    /// as it does at once under memory pressure.
    static var relieved: Int {
        malloc_zone_pressure_relief(nil, 0)
        return current
    }

    static func megabytes(_ bytes: Int) -> Double {
        (Double(bytes) / 1_048_576 * 10).rounded() / 10
    }
}

/// The highest footprint between two `take()`s, sampled every 2 ms on its
/// own thread: tiles are drawn and dropped faster than the steps that cause
/// them.
nonisolated final class FootprintPeak: @unchecked Sendable {
    private let state = NSLock()
    private var peak = 0
    private var running = true

    init() {
        let thread = Thread { [self] in
            while state.withLock({ running }) {
                let now = Footprint.current
                state.withLock { peak = max(peak, now) }
                usleep(2000)
            }
        }
        thread.start()
    }

    /// The peak since the last call, which starts a new interval.
    func take() -> Int {
        let now = Footprint.current
        return state.withLock {
            defer { peak = now }
            return max(peak, now)
        }
    }

    func stop() {
        state.withLock { running = false }
    }
}

/// The budgets for a screen of `width` × `height` pixels, per scenario,
/// from what the viewer keeps by design (all in bytes of footprint above the
/// process before the document opened):
/// - `tiles`: the whole 1024 px tiles that cover the screen, (columns + 1) ×
///   (rows + 1), as the screen seldom starts on a tile edge. Core Animation
///   keeps each tile it draws once (its bitmap, which hayro renders into),
///   and draws at most 1.2 × the screen's pixel density at rest
///   (`DocumentView.tileDensityLimit`).
/// - `screen`: the screen's pixels × 4. The pages on screen may hold one
///   screenful more than they show before their tiles are replaced, and the
///   pages just off screen one screenful (`DocumentView.limitTiles`).
/// - hayro: per thread of the core its glyph cache (`GLYPH_BUDGET`, 4 MB), its
///   render buffers (≤ 4 MB measured) and a tile in flight (4 MB); the
///   decoded page content (`DECODED_BUDGET`, 8 MB), the search strings
///   (`PageStrings.byteBudget`, 8 MB) and the idle tile buffers
///   (`TileBuffers.limit` × 4 MB). Measured: 108–117 MB given back by a
///   memory warning after zooming in a 1440 × 900 window. At the fit the
///   glyph caches hold one scale's glyphs (`hayroAtFit`: a memory warning
///   after scrolling gives back nothing measurable).
/// - `view`: the page layers, the text of the pages near the screen and the
///   UI frameworks' own, 12 MB.
/// Nothing depends on the document's length.
nonisolated struct MemoryBudget {
    let screen: Int
    let tiles: Int

    init(width: CGFloat, height: CGFloat) {
        screen = Int(width * height) * 4
        tiles = (Int((width / 1024).rounded(.up)) + 1) * (Int((height / 1024).rounded(.up)) + 1) * TileBuffers.size
    }

    static var hayro: Int {
        HayroDocument.workerCount * (12 << 20) + (8 << 20) + PageStrings.byteBudget + TileBuffers.limit * TileBuffers.size
    }

    static var hayroAtFit: Int {
        HayroDocument.workerCount * (4 << 20) + (8 << 20) + PageStrings.byteBudget + TileBuffers.limit * TileBuffers.size
    }

    static let view = 12 << 20

    /// At rest: open, settled after any scenario, after a memory warning.
    /// The screen's tiles and the neighbours' screenful.
    var idle: Int { tiles + screen + Self.hayro + Self.view }

    /// At rest at the fit after moving through pages: as `idle`, with
    /// hayro's caches at one scale.
    var settled: Int { tiles + screen + Self.hayroAtFit + Self.view }

    /// Moving through pages at the fit (two-up, page by page, a selection,
    /// resizing): pages leaving the screen keep their tiles until the next
    /// check, so one screenful more.
    var moving: Int { tiles + 2 * screen + Self.hayroAtFit + Self.view }

    /// Scrolling and flinging 1.5 screens a frame: a whole screen of new
    /// tiles lands before the old ones go.
    var scrolling: Int { 2 * tiles + 3 * screen + Self.hayroAtFit + Self.view }

    /// Zooming in and out and panning while zoomed: a page whose tiles are
    /// replaced keeps the old ones (clipped to what was shown, ≤ `tiles`)
    /// under the new ones (≤ `tiles`), the lower levels drawn on the way
    /// out (≤ `tiles` / 3) and in flight, and the screenfuls above. Measured
    /// 2.8–3 × `tiles` above hayro in both Mac windows.
    var zooming: Int { 3 * tiles + 2 * screen + Self.hayro + Self.view }

    /// Left behind by a closed document, once the allocator has given back
    /// the free memory it keeps: what the allocator can't give back of
    /// pages that held hayro's caches (measured on the Mac after zooming in
    /// a 6K window, sharing a host with other tests: 44–48 MB, of it 35 MB
    /// of Malloc Large and nothing live of the document's; in a host of its
    /// own ≤ 38 MB), half of hayro's budget. Repeated opening adds nothing
    /// (`reopenTenTimes`).
    static var closed: Int { hayro / 2 }

    /// More of the same scrolling or zooming ends no more than this above
    /// the earlier rounds.
    static let growth = 12 << 20
}

/// The readings of one test, for the log and the failure messages.
/// TEST_RUNNER_NIGHTPDF_MEMLOG=<file> appends them to a file.
nonisolated struct MemoryLog {
    let name: String

    func note(_ label: String, now: Int, peak: Int) {
        let drawn = TiledPageLayer.allDrawn.withLock { $0 }
        let line = "MEM \(name) \(label) now \(Footprint.megabytes(now)) peak \(Footprint.megabytes(peak))"
            + " tiles \(drawn.tiles) \(drawn.pixels / 1_000_000) Mpx (\(drawn.inPlace) in place), at most \(drawn.mostInFlight) at once"
        print(line)
        guard let path = ProcessInfo.processInfo.environment["NIGHTPDF_MEMLOG"],
              let handle = FileHandle(forWritingAtPath: path) ?? {
                  FileManager.default.createFile(atPath: path, contents: nil)
                  return FileHandle(forWritingAtPath: path)
              }()
        else { return }
        handle.seekToEndOfFile()
        handle.write(Data((line + "\n").utf8))
        try? handle.close()
    }
}

extension TestPDF {
    /// A long document of dense text pages (headings, body, small print and
    /// a ruled box), each page's text its own: the shape of a long report.
    static func long(pages count: Int) -> Data {
        let font = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>"
        let bold = "<< /Type /Font /Subtype /Type1 /BaseFont /Times-Bold /Encoding /WinAnsiEncoding >>"
        let page = "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 \(font) /F2 \(bold) >> >> /Contents {0} 0 R >>"
        let words = ["night", "reader", "page", "memory", "tile", "glyph", "budget", "scroll", "zoom", "layer",
                     "render", "document", "search", "thumbnail", "selection", "window"]
        let contents = (0..<count).map { index in
            var content = "BT /F2 20 Tf 72 740 Td (Chapter \(index / 20 + 1), page \(index + 1)) Tj ET\n"
            content += "0.2 G 1 w 66 80 480 640 re S\n"
            content += "BT /F1 9.5 Tf 12 TL 72 712 Td\n"
            for line in 0..<50 {
                let text = (0..<14).map { words[(index * 7 + line * 3 + $0 * 5) % words.count] }.joined(separator: " ")
                content += "(\(text)) '\n"
            }
            content += "ET\nBT /F1 7 Tf 72 90 Td (Footnote \(index + 1): small print at seven points.) Tj ET"
            return [stream(content)]
        }
        return make(pages: Array(repeating: page, count: count), extras: contents)
    }
}

extension Trait where Self == ConditionTrait {
    /// The memory suites read the whole process's footprint, so they run on
    /// their own, in Release: scripts/run-memory-tests.sh sets
    /// NIGHTPDF_MEMORY_TESTS. Beside the other suites (which run in
    /// parallel) the readings would be theirs too.
    static var memoryTests: Self {
        .enabled(if: ProcessInfo.processInfo.environment["NIGHTPDF_MEMORY_TESTS"] != nil,
                 "scripts/run-memory-tests.sh")
    }
}
