//
//  HayroCore.swift
//  NightPdf
//

import Foundation
internal import NightPdfCore

/// Swift face of the Rust core in rust/nightpdf-core. Safe to call from any thread.
nonisolated enum HayroCore {
    /// The number of pages hayro finds, or nil when it can't open the data.
    static func pageCount(of data: Data) -> Int? {
        guard !data.isEmpty else { return nil }
        // Rust borrows the bytes without copying and releases the NSData when it is done.
        let bytes = data as NSData
        let owner = Unmanaged.passRetained(bytes).toOpaque()
        var err: Int32 = NPC_OK
        guard let doc = npc_doc_open(
            bytes.bytes.assumingMemoryBound(to: UInt8.self), bytes.length, owner,
            { owner in owner.map { Unmanaged<NSData>.fromOpaque($0).release() } }, &err
        ) else { return nil }
        defer { npc_doc_free(doc) }
        return Int(npc_doc_page_count(doc))
    }
}
