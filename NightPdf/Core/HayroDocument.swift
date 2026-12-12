//
//  HayroDocument.swift
//  NightPdf
//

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
/// thumbnails, text) runs on `HayroExecutor`, where each thread keeps its own
/// Rust worker for this document; the rest is cheap and safe on any thread.
nonisolated final class HayroDocument: @unchecked Sendable, HayroExecutor.Trimmable {
    nonisolated enum OpenError: Error, Equatable {
        /// Not a PDF, damaged beyond repair, or an encryption hayro can't read.
        case invalid
        /// Needs a user password; we never ask for one.
        case passwordRequired
        /// A PDF without pages.
        case empty
    }

    /// A Rust call that failed, with its `NPC_ERR_*` code.
    nonisolated struct CoreError: Error, Equatable {
        let code: Int32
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
    }

    /// The executor key. Not `ObjectIdentifier(self)`: a new document can get a
    /// freed one's address before the executor has dropped the old workers.
    let id: UInt64
    let pageCount: Int
    let pages: [PageGeometry]
    let outline: [OutlineNode]
    /// Each outline entry's page, by entry id, for entries that have one.
    let outlinePageIndices: [OutlineNode.ID: Int]
    /// False when the file's permissions forbid copying its text.
    let allowsCopying: Bool

    private let handle: OpaquePointer   // npc_doc
    private let cache = OSAllocatedUnfairLock(initialState: Cache())

    private static let nextID = Atomic<UInt64>(0)
    /// Page texts kept for selection and accessibility.
    static let textCacheLimit = 24

    /// Throws `.invalid` for empty data without asking Rust.
    init(data: Data) throws(OpenError) {
        let handle = try Self.open(data)
        let pageCount = Int(npc_doc_page_count(handle))
        var infos = [npc_page_info](repeating: npc_page_info(), count: pageCount)
        guard npc_doc_page_infos(handle, 0, UInt32(pageCount), &infos) == NPC_OK else {
            npc_doc_free(handle)
            throw .invalid
        }
        self.handle = handle
        self.pageCount = pageCount
        pages = infos.map(PageGeometry.init)
        id = Self.nextID.add(1, ordering: .relaxed).newValue
        allowsCopying = npc_doc_flags(handle) & NPC_DOC_NO_COPY == 0
        (outline, outlinePageIndices) = Self.outline(of: handle, pageCount: pageCount)
        HayroExecutor.shared.trimOnMemoryPressure(self)
    }

    deinit {
        // May run on any thread, an executor thread included: `release` only
        // queues the work. Rust frees the bytes once the workers are gone too.
        HayroExecutor.shared.release(id)
        npc_doc_free(handle)
    }

    /// Whether the data opens as a PDF with pages (for reloading a changed file).
    static func isOpenable(_ data: Data) -> Bool {
        guard let handle = try? open(data) else { return false }
        defer { npc_doc_free(handle) }
        return npc_doc_page_count(handle) > 0
    }

    // MARK: - Links

    /// The page's links, read once and then kept.
    func links(onPage page: Int) -> [PageLink] {
        guard page >= 0, page < pageCount else { return [] }
        if let links = cache.withLock({ $0.links[page] }) { return links }

        var result = npc_links()
        let links: [PageLink]
        if npc_doc_links(handle, UInt32(page), &result) == NPC_OK, let base = result.links {
            links = (0..<Int(result.count)).map { PageLink(base[$0], in: result) }
        } else {
            links = []
        }
        npc_blob_free(result.blob)
        cache.withLock { $0.links[page] = links }
        return links
    }

    // MARK: - Text

    /// Extracts the page's text on the executor. Kept (the last
    /// `textCacheLimit` pages) unless it was for search, which walks every
    /// page and would push out the pages on screen.
    func text(onPage page: Int, lane: HayroExecutor.Lane) async throws -> PageText {
        if let text = textIfLoaded(onPage: page) { return text }
        guard page >= 0, page < pageCount else { throw CoreError(code: NPC_ERR_PAGE_RANGE) }
        let text = try await HayroExecutor.shared.run(lane, key: id, make: makeWorker) { worker in
            try (worker as! Worker).text(onPage: page)
        }
        if lane != .search { remember(text) }
        return text
    }

    /// Like `text(onPage:lane:)` on the interactive lane, but blocks the
    /// calling thread (about a millisecond for a typical page). For a
    /// selection that needs a page right away. Not on an executor thread.
    func textSync(onPage page: Int) throws -> PageText {
        if let text = textIfLoaded(onPage: page) { return text }
        guard page >= 0, page < pageCount else { throw CoreError(code: NPC_ERR_PAGE_RANGE) }
        let text = try HayroExecutor.shared.runSync(.interactive, key: id, make: makeWorker) { worker in
            try (worker as! Worker).text(onPage: page)
        }
        remember(text)
        return text
    }

    func textIfLoaded(onPage page: Int) -> PageText? {
        cache.withLock { cache in
            guard let text = cache.texts[page] else { return nil }
            cache.touch(page)
            return text
        }
    }

    private func remember(_ text: PageText) {
        let evicted: [PageText] = cache.withLock { cache in
            cache.texts[text.pageIndex] = text
            cache.touch(text.pageIndex)
            var evicted: [PageText] = []
            while cache.order.count > Self.textCacheLimit {
                if let old = cache.texts.removeValue(forKey: cache.order.removeFirst()) { evicted.append(old) }
            }
            return evicted
        }
        withExtendedLifetime(evicted) {}   // freed outside the lock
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
        let rendered = try? await HayroExecutor.shared.run(.thumbnail, key: id, make: makeWorker) { worker in
            Signposts.signposter.withIntervalSignpost("Render Thumbnail") {
                (worker as! Worker).render(tile).map(SendableImage.init)
            }
        }
        guard let image = rendered?.image else { return nil }
        Signposts.end("Open Document")
        #if os(macOS)
        return NSImage(cgImage: image, size: imageSize)
        #else
        return UIImage(cgImage: image, scale: scale, orientation: .up)
        #endif
    }

    /// Renders a tile, blocking until it's done. For the tiled page layers'
    /// drawing threads; never call it on an executor thread.
    func renderTile(_ tile: Tile) -> CGImage? {
        guard tile.pageIndex >= 0, tile.pageIndex < pageCount else { return nil }
        let image = try? HayroExecutor.shared.runSync(.visible, key: id, make: makeWorker) { worker in
            (worker as! Worker).render(tile)
        }
        guard let image else { return nil }
        Signposts.end("Open Document")
        return image
    }

    // MARK: - Memory

    /// Drops decoded page content and cached text: re-parses the file, then
    /// lets every executor thread drop its worker's caches and old parse (in
    /// that order, or the workers would rebuild from the old parse).
    func trim() {
        npc_doc_trim(handle)
        HayroExecutor.shared.trim(key: id)
        let texts = cache.withLock { cache in
            defer {
                cache.texts.removeAll()
                cache.order.removeAll()
            }
            return cache.texts
        }
        withExtendedLifetime(texts) {}
    }

    // MARK: - Private

    /// Holds the document strongly only while a job is queued or running.
    private var makeWorker: @Sendable () throws -> any HayroExecutor.ThreadContext {
        { [self] in try Worker(document: handle) }
    }

    private static func open(_ data: Data) throws(OpenError) -> OpaquePointer {
        _ = logInstalled
        guard !data.isEmpty else { throw .invalid }
        // Rust borrows the bytes and releases the NSData when it's done with
        // them, on every path, failures included.
        let bytes = data as NSData
        let owner = Unmanaged.passRetained(bytes).toOpaque()
        var error = NPC_OK
        let handle = npc_doc_open(bytes.bytes.assumingMemoryBound(to: UInt8.self), bytes.length, owner,
                                  { owner in owner.map { Unmanaged<NSData>.fromOpaque($0).release() } }, &error)
        guard let handle else {
            switch error {
            case NPC_ERR_PASSWORD: throw .passwordRequired
            case NPC_ERR_NO_PAGES: throw .empty
            default: throw .invalid
            }
        }
        return handle
    }

    /// The outline comes as a pre-order list with depths; ids are given in
    /// the same order, each before its children's.
    private static func outline(of handle: OpaquePointer,
                                pageCount: Int) -> ([OutlineNode], [OutlineNode.ID: Int]) {
        var result = npc_outline()
        defer { npc_blob_free(result.blob) }
        guard npc_doc_outline(handle, &result) == NPC_OK, let items = result.items else { return ([], [:]) }
        let count = Int(result.count)
        var index = 0
        var nextID = 0
        var pages: [OutlineNode.ID: Int] = [:]

        func title(_ item: npc_outline_item) -> String {
            let end = UInt64(item.title_off) + UInt64(item.title_len)
            guard item.has_title != 0, let strings = result.strings, end <= UInt64(result.strings_len) else {
                return "Untitled"
            }
            let bytes = UnsafeBufferPointer(start: strings + Int(item.title_off), count: Int(item.title_len))
            return String(decoding: bytes, as: UTF8.self)
        }

        func build(depth: UInt32) -> [OutlineNode] {
            var nodes: [OutlineNode] = []
            while index < count, items[index].depth == depth {
                let item = items[index]
                index += 1
                nextID += 1
                let id = nextID
                var destination: PageDestination?
                if Int(item.action.kind) == NPC_ACTION_GOTO, let resolved = PageDestination(item.action.dest),
                   resolved.pageIndex < pageCount {
                    destination = resolved
                    pages[id] = resolved.pageIndex
                }
                var children: [OutlineNode] = []
                while index < count, items[index].depth > depth {
                    children += build(depth: items[index].depth)
                }
                nodes.append(OutlineNode(id: id, title: title(item), destination: destination,
                                         children: children.isEmpty ? nil : children))
            }
            return nodes
        }

        var nodes: [OutlineNode] = []
        while index < count {
            nodes += build(depth: items[index].depth)
        }
        return (nodes, pages)
    }

    /// Rust's messages go to the unified log; installed with the first document.
    private static let logInstalled: Bool = {
        npc_set_log { level, utf8, length in
            let text = String(decoding: UnsafeRawBufferPointer(start: utf8, count: length), as: UTF8.self)
            DebugLog.hayro(level: Int(level), text)
        }
        return true
    }()

    private struct Cache: @unchecked Sendable {
        var links: [Int: [PageLink]] = [:]
        var texts: [Int: PageText] = [:]
        /// Page texts, least recently used first.
        var order: [Int] = []

        mutating func touch(_ page: Int) {
            order.removeAll { $0 == page }
            order.append(page)
        }
    }

    private struct SendableImage: @unchecked Sendable {
        let image: CGImage
    }

    /// This document's Rust worker on one executor thread: made, used and
    /// freed there. Holds Rust's own reference to the document, never the
    /// `HayroDocument`, so it doesn't keep the document alive.
    private nonisolated final class Worker: HayroExecutor.ThreadContext {
        private let handle: OpaquePointer   // npc_worker

        init(document: OpaquePointer) throws {
            var error = NPC_OK
            guard let handle = npc_worker_new(document, &error) else { throw CoreError(code: error) }
            self.handle = handle
        }

        deinit {
            npc_worker_free(handle)
        }

        func trim() {
            npc_worker_trim(handle)
        }

        func text(onPage page: Int) throws -> PageText {
            var error = NPC_OK
            guard let text = npc_text_extract(handle, UInt32(page), &error) else { throw CoreError(code: error) }
            return PageText(handle: text, pageIndex: page)
        }

        /// RGBA, top row first, opaque; nil if Rust reports an error.
        func render(_ tile: Tile) -> CGImage? {
            let width = tile.width, height = tile.height
            guard width > 0, height > 0, width <= 8192, height <= 8192,
                  tile.scale.isFinite, tile.origin.x.isFinite, tile.origin.y.isFinite else { return nil }
            let length = width * height * 4
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: length, alignment: 16)
            var flags = tile.night ? NPC_RENDER_NIGHT : 0
            #if os(macOS)
            // Text as heavy as the Mac's font smoothing draws it everywhere
            // else; iOS draws text unsmoothed, as hayro does.
            flags |= NPC_RENDER_EMBOLDEN
            #endif
            var request = npc_tile(page: UInt32(tile.pageIndex), flags: flags,
                                   scale: Double(tile.scale), origin_x: Double(tile.origin.x),
                                   origin_y: Double(tile.origin.y), width: UInt32(width), height: UInt32(height))
            let code = npc_render(handle, &request, buffer.assumingMemoryBound(to: UInt8.self), length)
            guard code == NPC_OK,
                  let provider = CGDataProvider(dataInfo: nil, data: buffer, size: length,
                                                releaseData: { _, data, _ in UnsafeMutableRawPointer(mutating: data).deallocate() })
            else {
                if code != NPC_OK {
                    DebugLog.hayro(level: 1, "render page \(tile.pageIndex) failed: \(code)")
                }
                buffer.deallocate()
                return nil
            }
            return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                           space: Self.sRGB,
                           bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue
                                                    | CGBitmapInfo.byteOrder32Big.rawValue),
                           provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        }

        private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    }
}

nonisolated extension PageGeometry {
    init(_ info: npc_page_info) {
        let t = info.transform
        self.init(cropBox: CGRect(x: info.crop_x0, y: info.crop_y0,
                                  width: info.crop_x1 - info.crop_x0, height: info.crop_y1 - info.crop_y0),
                  rotation: Int(info.rotation), size: CGSize(width: info.width, height: info.height),
                  toDisplay: CGAffineTransform(a: t.0, b: t.1, c: t.2, d: t.3, tx: t.4, ty: t.5))
    }
}
