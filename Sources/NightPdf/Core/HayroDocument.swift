//
//  HayroDocument.swift
//  NightPdf
//

import CoreGraphics
import Foundation
internal import NightPdfCore

extension OutlineEntry: @retroactive Identifiable {}
extension SearchMatch: @retroactive Identifiable {}

/// An open PDF: the Rust core's document (`core`, for any thread), and what Swift adds to it. The
/// bytes are shared with Rust without a copy.
final class HayroDocument: Sendable {
    let core: NightPdfCore.Document
    let pages: [PageBox]
    let outline: [OutlineEntry]

    var pageCount: Int { pages.count }

    /// Throws a `CoreError`: `Invalid`, or `NoPages`.
    init(data: Data) throws {
        _ = Self.logInstalled
        core = try NightPdfCore.Document.open(source: MappedBytes(data: data as NSData))
        pages = core.pages()
        outline = core.outline()
    }

    // MARK: - Calls that wait for the core's threads

    func text(onPage page: Int) async throws -> PageText {
        try await cancellable { try await $0.text(page: page, cancel: $1) }
    }

    func text(of span: TextSpan) async throws -> String {
        try await cancellable { try await $0.spanTextLoading(span: span, cancel: $1) }
    }

    func snippet(for match: SearchMatch) async throws -> Snippet {
        try await cancellable { try await $0.snippet(page: match.page, range: match.range, cancel: $1) }
    }

    /// Runs a call that ends as soon as the task is cancelled.
    private func cancellable<Result: Sendable>(
        _ call: @Sendable (NightPdfCore.Document, CancelToken) async throws -> Result
    ) async throws -> Result {
        let token = CancelToken()
        return try await withTaskCancellationHandler {
            try await call(core, token)
        } onCancel: {
            token.cancel()
        }
    }

    // MARK: - Rendering

    /// The bitmaps tiles are drawn in, Core Animation's and ours: premultiplied BGRA in sRGB.
    static let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    /// Renders a tile into such a bitmap, from its top left pixel at `data` on, blocking until it's
    /// done: no image for Core Graphics to draw, which converts it into buffers of its own and keeps
    /// them (2–3 MB a drawing thread, 55 MB at the Mac's top zoom in a 6K window).
    func render(_ tile: Tile, into data: UnsafeMutableRawPointer, bytesPerRow: Int) -> Bool {
        let address = UInt64(UInt(bitPattern: data))
        guard (try? core.renderTile(tile: tile, address: address, bytesPerRow: bytesPerRow)) != nil else { return false }
        Signposts.end("Open Document")
        return true
    }

    func image(of tile: Tile) -> CGImage? {
        guard let context = CGContext(data: nil, width: tile.width, height: tile.height, bitsPerComponent: 8,
                                      bytesPerRow: tile.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: Self.bitmapInfo),
              let data = context.data, render(tile, into: data, bytesPerRow: context.bytesPerRow) else { return nil }
        return context.makeImage()
    }

    // MARK: - Private

    /// Rust's messages go to the unified log; installed with the first document.
    private static let logInstalled: Void = setLogSink(sink: CoreLog())
}

/// The document's bytes, lent to Rust: it reads the address and length once, and keeps this object
/// (so the bytes) for as long as it uses them.
private final class MappedBytes: ByteSource, @unchecked Sendable {
    /// Immutable and only read.
    let data: NSData

    init(data: NSData) {
        self.data = data
    }

    func address() -> UInt64 {
        UInt64(UInt(bitPattern: data.bytes))
    }

    func length() -> UInt64 {
        UInt64(data.length)
    }
}

/// Where the core's messages go. Called on the core's threads: it must not block or call back into
/// the core.
private final class CoreLog: LogSink {
    func log(level: UInt8, message: String) {
        DebugLog.hayro(level: Int(level), message)
    }
}
