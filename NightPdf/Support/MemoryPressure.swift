//
//  MemoryPressure.swift
//  NightPdf
//

import Foundation
import os

/// Gives memory back when the system runs low: every registered object is
/// trimmed on a memory pressure warning, for as long as it lives.
nonisolated final class MemoryPressure: @unchecked Sendable {
    static let shared = MemoryPressure()

    /// Something that can give memory back when the system runs low.
    protocol Trimmable: AnyObject, Sendable {
        func trim()
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Calls `object.trim()` on memory pressure warnings for as long as the
    /// object lives.
    func register(_ object: any Trimmable) {
        state.withLock { state in
            state.objects.removeAll { $0.object == nil }
            state.objects.append(WeakTrimmable(object: object))
            guard state.source == nil else { return }
            let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical],
                                                                 queue: .global(qos: .utility))
            source.setEventHandler { [weak self] in self?.handleMemoryPressure() }
            source.resume()
            state.source = source
        }
    }

    func handleMemoryPressure() {
        let objects = state.withLock { $0.objects.compactMap(\.object) }
        for object in objects { object.trim() }
    }

    private struct WeakTrimmable {
        weak var object: (any Trimmable)?
    }

    private struct State: @unchecked Sendable {
        var objects: [WeakTrimmable] = []
        var source: (any DispatchSourceMemoryPressure)?
    }
}
