//
//  HayroDocument.swift
//  NightPdf
//

import Accelerate
import CoreGraphics
import Foundation
import os
import Synchronization
internal import NightPdfCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// An entry of a document's contents. Ids count up from 1 in reading order;
/// `children` is nil for a leaf.
nonisolated struct OutlineNode: Identifiable, Sendable, Equatable {
    let id: Int
    let title: String
    let destination: PageDestination?
    let children: [OutlineNode]?
}

/// An open PDF, parsed by the Rust core (hayro). The bytes are shared with
/// Rust without a copy. Everything that interprets page content (tiles,
/// thumbnails, text) runs on the core's own threads, where each thread keeps
/// its own worker for this document; the rest is cheap and safe on any thread.
nonisolated final class HayroDocument: @unchecked Sendable, MemoryPressure.Trimmable {
    nonisolated enum OpenError: Error, Equatable {
        /// Not a PDF, damaged beyond repair, password protected, or an encryption hayro can't read.
        case invalid
        /// A PDF without pages.
        case empty
    }

    /// A call into the core that failed. A cancelled call throws
    /// `CancellationError` instead.
    nonisolated enum Failure: Error, Equatable {
        /// A page index past the last page.
        case pageRange
        /// The page couldn't be read or drawn.
        case failed
    }

    /// What a tile's pixels are for: the Mac draws screen text heavier, to
    /// match its font smoothing; print output never is.
    nonisolated enum Output: Sendable {
        case screen, print
    }

    /// A piece of a page to render, in device pixels of the page laid out at
    /// `scale` pixels per display point.
    nonisolated struct Tile: Sendable, Equatable {
        var pageIndex: Int
        var scale: CGFloat
        /// The tile's top-left corner; may be fractional.
        var origin: CGPoint
        var width: Int
        var height: Int
        /// Dark pages: the night transform over the whole tile.
        var night: Bool
        var output: Output = .screen
    }

    /// Tells documents apart in tests; never reused.
    let id: UInt64
    let pageCount: Int
    let pages: [PageGeometry]
    let outline: [OutlineNode]
    /// Each outline entry's page, by entry id, for entries that have one.
    let outlinePageIndices: [OutlineNode.ID: Int]

    private let core: NightPdfCore.Document
    private let cache = OSAllocatedUnfairLock(initialState: Cache())

    private static let nextID = Atomic<UInt64>(0)
    /// Page texts kept for selection and accessibility.
    static let textCacheLimit = 24
    /// Pages whose links are kept for hover, taps and accessibility.
    static let linkCacheLimit = 64

    /// The most threads the core renders on.
    static var workerCount: Int { Int(NightPdfCore.workerCount()) }

    /// Lets the core's threads drop every document's glyph caches and render
    /// buffers, without re-parsing (for tests that settle memory with a
    /// document open).
    static func trimAllWorkers() {
        NightPdfCore.trimAllWorkers()
    }

    /// Throws `.invalid` for empty data without asking Rust.
    init(data: Data) throws(OpenError) {
        let core = try Self.open(data)
        self.core = core
        pageCount = Int(core.pageCount())
        pages = core.pages().map { page in
            let t = page.toDisplay
            return PageGeometry(cropBox: CGRect(page.crop), rotation: Int(page.rotation),
                                size: CGSize(width: page.width, height: page.height),
                                toDisplay: CGAffineTransform(a: t.a, b: t.b, c: t.c, d: t.d, tx: t.tx, ty: t.ty))
        }
        id = Self.nextID.add(1, ordering: .relaxed).newValue
        (outline, outlinePageIndices) = Self.outline(of: core, pageCount: pageCount)
        MemoryPressure.shared.register(self)
        TileBuffers.documentOpened()
    }

    deinit {
        // May run on any thread, one of the core's included: the core only
        // queues the release of its workers, and frees the bytes after them.
        TileBuffers.documentClosed()
    }

    /// Whether the data opens as a PDF with pages (for reloading a changed file).
    static func isOpenable(_ data: Data) -> Bool {
        guard let core = try? open(data) else { return false }
        return core.pageCount() > 0
    }

    /// The number of pages, if the data opens as a PDF with pages.
    static func pageCount(of data: Data) -> Int? {
        guard let core = try? open(data), core.pageCount() > 0 else { return nil }
        return Int(core.pageCount())
    }

    // MARK: - Links

    /// The page's links, read once and then kept (the last `linkCacheLimit`
    /// pages).
    func links(onPage page: Int) -> [PageLink] {
        guard page >= 0, page < pageCount else { return [] }
        let cached: [PageLink]? = cache.withLock { cache in
            guard let links = cache.links[page] else { return nil }
            cache.linkOrder.touch(page)
            return links
        }
        if let cached { return cached }

        let links = ((try? core.links(page: UInt32(page))) ?? []).map(PageLink.init)
        let evicted: [[PageLink]] = cache.withLock { cache in
            cache.links[page] = links
            cache.linkOrder.touch(page)
            var evicted: [[PageLink]] = []
            while cache.linkOrder.count > Self.linkCacheLimit {
                if let old = cache.links.removeValue(forKey: cache.linkOrder.removeFirst()) { evicted.append(old) }
            }
            return evicted
        }
        withExtendedLifetime(evicted) {}   // freed outside the lock
        return links
    }

    /// Pages whose links are kept (for tests).
    var cachedLinkPages: Int {
        cache.withLock { $0.links.count }
    }

    // MARK: - Text

    /// Extracts the page's text on the core's threads, ahead of the tiles (a
    /// press or a drag waits for it). Kept (the last `textCacheLimit` pages).
    func text(onPage page: Int) async throws -> PageText {
        if let text = textIfLoaded(onPage: page) { return text }
        guard page >= 0, page < pageCount else { throw Failure.pageRange }
        let core = core
        let token = NightPdfCore.CancelToken()
        let extracted: NightPdfCore.PageText
        do {
            extracted = try await withTaskCancellationHandler {
                try await core.text(page: UInt32(page), lane: .interactive, cancel: token)
            } onCancel: {
                token.cancel()
            }
        } catch {
            throw Self.translated(error)
        }
        let text = PageText(extracted, pageIndex: page)
        remember(text)
        return text
    }

    /// Like `text(onPage:)`, but blocks the
    /// calling thread until the page's text is extracted, which waits only
    /// for the core's threads to finish what they are drawing (not for the
    /// tiles queued behind). For a selection that needs a page right away.
    func textSync(onPage page: Int) throws -> PageText {
        if let text = textIfLoaded(onPage: page) { return text }
        guard page >= 0, page < pageCount else { throw Failure.pageRange }
        let extracted: NightPdfCore.PageText
        do {
            extracted = try core.textBlocking(page: UInt32(page))
        } catch {
            throw Self.translated(error)
        }
        let text = PageText(extracted, pageIndex: page)
        remember(text)
        return text
    }

    func textIfLoaded(onPage page: Int) -> PageText? {
        cache.withLock { cache in
            guard let text = cache.texts[page] else { return nil }
            cache.textOrder.touch(page)
            return text
        }
    }

    private func remember(_ text: PageText) {
        let evicted: [PageText] = cache.withLock { cache in
            cache.texts[text.pageIndex] = text
            cache.textOrder.touch(text.pageIndex)
            var evicted: [PageText] = []
            while cache.textOrder.count > Self.textCacheLimit {
                if let old = cache.texts.removeValue(forKey: cache.textOrder.removeFirst()) { evicted.append(old) }
            }
            return evicted
        }
        withExtendedLifetime(evicted) {}   // freed outside the lock
    }

    // MARK: - Search

    /// A search under way in the core, for `query` from `page` on (see
    /// `NightPdfCore.Search`).
    nonisolated final class Search: Sendable {
        private let core: NightPdfCore.Search

        fileprivate init(_ core: NightPdfCore.Search) {
            self.core = core
        }

        /// The matches found since the last call, in the order searched;
        /// throws `CancellationError` once the task is cancelled.
        func next() async throws -> (pages: [PageMatches], isCapped: Bool, isDone: Bool) {
            let core = core
            let update: NightPdfCore.SearchUpdate
            do {
                update = try await withTaskCancellationHandler {
                    try await core.nextUpdate()
                } onCancel: {
                    core.cancel()
                }
            } catch {
                throw HayroDocument.translated(error)
            }
            let pages = update.pages.map { page in
                PageMatches(pageIndex: Int(page.page), ranges: page.ranges.map {
                    NSRange(location: Int($0.start), length: Int($0.end - $0.start))
                })
            }
            return (pages, update.capped, update.done)
        }
    }

    func search(_ query: String, from page: Int) -> Search? {
        (try? core.search(query: query, start: UInt32(max(page, 0)))).map(Search.init)
    }

    /// The match at `range` of the page with some text on either side,
    /// whitespace collapsed; nil if the page can't be read.
    func snippet(for range: NSRange, onPage page: Int) async -> (head: String, match: String, tail: String)? {
        guard page >= 0, page < pageCount, range.location >= 0, range.length >= 0 else { return nil }
        let core = core
        let token = NightPdfCore.CancelToken()
        let snippet = try? await withTaskCancellationHandler {
            try await core.snippet(page: UInt32(page),
                                   range: NightPdfCore.TextRange(start: UInt32(range.location),
                                                                 end: UInt32(NSMaxRange(range))),
                                   cancel: token)
        } onCancel: {
            token.cancel()
        }
        return snippet.map { ($0.head, $0.matched, $0.tail) }
    }

    /// Lets go of the page texts searches keep.
    func dropSearchTexts() {
        core.dropSearchTexts()
    }

    // MARK: - Rendering

    /// The page fitted into `size` points, at `scale` pixels per point, in
    /// dark colors when `inverted`. Nil if the task is cancelled before its
    /// turn or the page can't be rendered.
    func thumbnail(page: Int, fitting size: CGSize, scale: CGFloat, inverted: Bool) async -> PlatformImage? {
        guard page >= 0, page < pages.count, !Task.isCancelled else { return nil }
        let pageSize = pages[page].size
        let fit = min(size.width / pageSize.width, size.height / pageSize.height)
        guard fit.isFinite, fit > 0, scale.isFinite, scale > 0 else { return nil }
        let imageSize = CGSize(width: pageSize.width * fit, height: pageSize.height * fit)
        let tile = Tile(pageIndex: page, scale: fit * scale, origin: .zero,
                        width: Int((imageSize.width * scale).rounded(.up)),
                        height: Int((imageSize.height * scale).rounded(.up)), night: inverted)
        guard let request = Self.request(tile) else { return nil }
        let core = core
        let token = NightPdfCore.CancelToken()
        // Waiting for a thread included: the time the Pages grid shows.
        let interval = Signposts.signposter.beginInterval("Render Thumbnail")
        let pixels: Data
        do {
            pixels = try await withTaskCancellationHandler {
                try await core.thumbnail(tile: request, cancel: token)
            } onCancel: {
                token.cancel()
            }
        } catch {
            Signposts.signposter.endInterval("Render Thumbnail", interval)
            Self.log(error, tile)
            return nil
        }
        let image = Self.image(rgba: pixels, width: tile.width, height: tile.height).flatMap(Self.displayable)
        Signposts.signposter.endInterval("Render Thumbnail", interval)
        guard let image else { return nil }
        Signposts.end("Open Document")
        #if os(macOS)
        return NSImage(cgImage: image, size: imageSize)
        #else
        return UIImage(cgImage: image, scale: scale, orientation: .up)
        #endif
    }

    /// Renders a tile, blocking until it's done. For the tiled page layers'
    /// drawing threads and printing; never on one of the core's threads.
    func renderTile(_ tile: Tile) -> CGImage? {
        let length = tile.width * tile.height * 4
        guard let buffer = pixels(tile),
              let provider = CGDataProvider(dataInfo: nil, data: buffer, size: length,
                                            releaseData: { _, data, size in
                                                TileBuffers.give(UnsafeMutableRawPointer(mutating: data), size)
                                            })
        else { return nil }
        Signposts.end("Open Document")
        return CGImage(width: tile.width, height: tile.height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: tile.width * 4, space: Self.sRGB,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue
                                                | CGBitmapInfo.byteOrder32Big.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// Where `renderTile(_:into:)` puts a tile: premultiplied BGRA rows,
    /// `bytesPerRow` apart, from the tile's top left pixel.
    struct TileTarget: @unchecked Sendable {
        let data: UnsafeMutableRawPointer
        let bytesPerRow: Int
    }

    /// Renders a tile straight into a bitmap (a tiled layer's own), blocking
    /// until it's done: no image for Core Graphics to draw, which converts
    /// it into buffers of its own and keeps them (2–3 MB a drawing thread,
    /// 55 MB at the Mac's top zoom in a 6K window). For the tiled page
    /// layers' drawing threads; never on one of the core's threads.
    func renderTile(_ tile: Tile, into target: TileTarget) -> Bool {
        let length = tile.width * tile.height * 4
        guard let buffer = pixels(tile) else { return false }
        defer { TileBuffers.give(buffer, length) }
        var source = vImage_Buffer(data: buffer, height: vImagePixelCount(tile.height),
                                   width: vImagePixelCount(tile.width), rowBytes: tile.width * 4)
        var destination = vImage_Buffer(data: target.data, height: vImagePixelCount(tile.height),
                                        width: vImagePixelCount(tile.width), rowBytes: target.bytesPerRow)
        // RGBX to BGRA, the X made opaque.
        let done = vImagePermuteChannelsWithMaskedInsert_ARGB8888(&source, &destination, [2, 1, 0, 3], 0x1,
                                                                  [0, 0, 0, 255], vImage_Flags(kvImageDoNotTile))
            == kvImageNoError
        if done { Signposts.end("Open Document") }
        return done
    }

    // MARK: - Memory

    /// Drops decoded page content and cached text and links: the core
    /// re-parses the file, then lets every one of its threads drop this
    /// document's caches and old parse. Frees the spare tile buffers too.
    func trim() {
        core.trim()
        TileBuffers.drain()
        let dropped = cache.withLock { cache in
            defer { cache = Cache() }
            return cache
        }
        withExtendedLifetime(dropped) {}   // freed outside the lock
    }

    // MARK: - Private

    /// The tile's RGBA pixels (opaque, top row first) in a buffer from
    /// `TileBuffers`, to give back; nil if the core reports an error.
    private func pixels(_ tile: Tile) -> UnsafeMutableRawPointer? {
        guard tile.pageIndex >= 0, tile.pageIndex < pageCount, let request = Self.request(tile) else { return nil }
        let length = tile.width * tile.height * 4
        let buffer = TileBuffers.take(length)
        // Rust writes straight into the buffer; Data only keeps bytes of its
        // own for the smallest sizes, copied back below.
        var data = Data(bytesNoCopy: buffer, count: length, deallocator: .none)
        do {
            try NightPdfCore.renderTile(document: core, tile: request, pixels: &data)
        } catch {
            Self.log(error, tile)
            TileBuffers.give(buffer, length)
            return nil
        }
        data.withUnsafeBytes { written in
            guard let base = written.baseAddress, base != UnsafeRawPointer(buffer) else { return }
            buffer.copyMemory(from: base, byteCount: length)
        }
        return buffer
    }

    /// The core's request for a tile, if the tile is one it can draw.
    private static func request(_ tile: Tile) -> NightPdfCore.Tile? {
        guard tile.pageIndex >= 0, tile.width > 0, tile.height > 0, tile.width <= 8192, tile.height <= 8192,
              tile.scale.isFinite, tile.origin.x.isFinite, tile.origin.y.isFinite else { return nil }
        return NightPdfCore.Tile(page: UInt32(tile.pageIndex), scale: Double(tile.scale),
                                 originX: Double(tile.origin.x), originY: Double(tile.origin.y),
                                 width: UInt32(tile.width), height: UInt32(tile.height), night: tile.night,
                                 output: tile.output == .print ? .print : .screen)
    }

    private static func open(_ data: Data) throws(OpenError) -> NightPdfCore.Document {
        _ = logInstalled
        guard !data.isEmpty else { throw .invalid }
        do {
            // Rust borrows the bytes for as long as it needs them.
            return try NightPdfCore.Document.open(source: MappedBytes(data: data as NSData))
        } catch NightPdfCore.CoreError.NoPages {
            throw .empty
        } catch {
            throw .invalid
        }
    }

    /// The error a caller sees for one from the core.
    fileprivate static func translated(_ error: any Error) -> any Error {
        switch error as? NightPdfCore.CoreError {
        case .Cancelled: return CancellationError()
        case .PageRange: return Failure.pageRange
        case .BlockingOnPool:
            assertionFailure("a blocking call on one of the core's threads")
            return Failure.failed
        default:
            DebugLog.hayro(level: 1, "\(error)")
            return Failure.failed
        }
    }

    private static func log(_ error: any Error, _ tile: Tile) {
        if case .Cancelled = error as? NightPdfCore.CoreError { return }
        DebugLog.hayro(level: 1, "render page \(tile.pageIndex) failed: \(error)")
    }

    /// Ids are given in reading order, each before its children's.
    private static func outline(of core: NightPdfCore.Document,
                                pageCount: Int) -> ([OutlineNode], [OutlineNode.ID: Int]) {
        guard let items = try? core.outline() else { return ([], [:]) }
        var nextID = 0
        var pages: [OutlineNode.ID: Int] = [:]

        func build(_ items: [NightPdfCore.OutlineItem]) -> [OutlineNode] {
            items.map { item in
                nextID += 1
                let id = nextID
                var destination: PageDestination?
                if case .goTo(let target) = item.action {
                    let resolved = PageDestination(target)
                    if resolved.pageIndex < pageCount {
                        destination = resolved
                        pages[id] = resolved.pageIndex
                    }
                }
                let children = build(item.children)
                return OutlineNode(id: id, title: item.title ?? "Untitled", destination: destination,
                                   children: children.isEmpty ? nil : children)
            }
        }

        let nodes = build(items)
        return (nodes, pages)
    }

    /// Rust's messages go to the unified log; installed with the first document.
    private static let logInstalled: Bool = {
        NightPdfCore.setLogSink(sink: CoreLog())
        return true
    }()

    private static func image(rgba pixels: Data, width: Int, height: Int) -> CGImage? {
        guard pixels.count == width * height * 4, let provider = CGDataProvider(data: pixels as CFData) else {
            return nil
        }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: sRGB,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue
                                                | CGBitmapInfo.byteOrder32Big.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// The image in the pixel format Core Animation shows as it is (BGRA,
    /// little-endian): in hayro's RGBA, every view showing a thumbnail would
    /// hold a converted copy of it.
    private static func displayable(_ image: CGImage) -> CGImage? {
        let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                bytesPerRow: 0, space: image.colorSpace ?? sRGB,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                    | CGBitmapInfo.byteOrder32Little.rawValue)
        context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context?.makeImage()
    }

    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    private struct Cache: @unchecked Sendable {
        var links: [Int: [PageLink]] = [:]
        /// Pages with links kept, least recently used first.
        var linkOrder: [Int] = []
        var texts: [Int: PageText] = [:]
        /// Page texts, least recently used first.
        var textOrder: [Int] = []
    }
}

nonisolated private extension Array where Element == Int {
    /// Moves the page to the most recently used end.
    mutating func touch(_ page: Int) {
        removeAll { $0 == page }
        append(page)
    }
}

/// The document's bytes, lent to Rust: it reads the address and length once,
/// and keeps this object (so the bytes) for as long as it uses them.
private nonisolated final class MappedBytes: NightPdfCore.ByteSource, @unchecked Sendable {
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

/// Where the core's messages go. Called on the core's threads: it must not
/// block or call back into the core.
private nonisolated final class CoreLog: NightPdfCore.LogSink, Sendable {
    func log(level: UInt8, message: String) {
        DebugLog.hayro(level: Int(level), message)
    }
}

/// Pixel buffers for rendered tiles. A whole tile's (1–4 MB) comes from a
/// few kept for reuse while a document is open, and goes back once copied
/// into the tile's bitmap (or, for an image, once the image is freed): a
/// fresh one per tile would fault in new pages for every tile, and the
/// allocator would keep the freed ones, which count in the footprint, to
/// hand out again anyway. Smaller and larger ones (edges, thumbnails,
/// printing) are allocated as usual.
nonisolated enum TileBuffers {
    static let size = Int(TiledPageLayer.tileSide * TiledPageLayer.tileSide) * 4
    /// One per thread of the core, and a couple for images being drawn.
    static let limit = HayroDocument.workerCount + 2
    private static let pool = OSAllocatedUnfairLock<(free: [UnsafeMutableRawPointer], documents: Int)>(
        uncheckedState: ([], 0))

    static func take(_ length: Int) -> UnsafeMutableRawPointer {
        guard isPooled(length) else { return .allocate(byteCount: length, alignment: 16) }
        return pool.withLockUnchecked { $0.free.popLast() } ?? .allocate(byteCount: size, alignment: 16)
    }

    /// Kept for the next tile while a document is open: one given back
    /// after the last closed (a tile in flight) is freed.
    static func give(_ buffer: UnsafeMutableRawPointer, _ length: Int) {
        guard isPooled(length) else {
            buffer.deallocate()
            return
        }
        let kept = pool.withLockUnchecked { pool in
            guard pool.documents > 0, pool.free.count < limit else { return false }
            pool.free.append(buffer)
            return true
        }
        if !kept { buffer.deallocate() }
    }

    /// Frees the kept ones (memory is short).
    static func drain() {
        let buffers = pool.withLockUnchecked { pool in
            defer { pool.free.removeAll() }
            return pool.free
        }
        for buffer in buffers { buffer.deallocate() }
    }

    static func documentOpened() {
        pool.withLockUnchecked { $0.documents += 1 }
    }

    /// Frees the kept ones once no document is open.
    static func documentClosed() {
        let last = pool.withLockUnchecked { pool in
            pool.documents -= 1
            return pool.documents == 0
        }
        if last { drain() }
    }

    private static func isPooled(_ length: Int) -> Bool {
        length >= size / 4 && length <= size
    }
}

nonisolated extension CGRect {
    init(_ rect: NightPdfCore.Rect) {
        self.init(x: rect.x0, y: rect.y0, width: rect.x1 - rect.x0, height: rect.y1 - rect.y0)
    }
}
