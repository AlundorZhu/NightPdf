//
//  HayroExecutorTests.swift
//  NightPdfTests
//

import Foundation
import os
import Testing
@testable import NightPdf

/// The executor decides what the reader sees first: visible tiles must never
/// wait behind search, and each document's Rust worker must live and die on
/// the thread that made it. These tests use fake contexts and private
/// executors.
@Suite(.timeLimit(.minutes(1)))
nonisolated struct HayroExecutorTests {
    @Test @concurrent func lanesRunInPriorityOrder() async throws {
        let executor = HayroExecutor(threadCount: 2)
        defer { executor.stop() }
        let log = Log()
        let make = Self.maker(log)
        let releaseThread1 = DispatchSemaphore(value: 0)
        let releaseThread0 = DispatchSemaphore(value: 0)

        // Thread 1 takes a search job and waits; thread 0 then takes a
        // visible job and waits too, so the rest queue up.
        let onThread1 = Task.detached {
            try await executor.run(.search, key: 1, make: make) { _ in log.add("A"); releaseThread1.wait() }
        }
        try await Self.waitUntil { log.events.contains("A") }
        let onThread0 = Task.detached {
            try await executor.run(.visible, key: 1, make: make) { _ in log.add("B"); releaseThread0.wait() }
        }
        try await Self.waitUntil { log.events.contains("B") }

        var tasks: [Task<Void, any Error>] = []
        for (index, (name, lane)) in [("S1", HayroExecutor.Lane.search), ("T1", .thumbnail), ("I1", .interactive),
                                      ("V1", .visible), ("S2", .search), ("V2", .visible)].enumerated() {
            tasks.append(Task.detached { try await executor.run(lane, key: 1, make: make) { _ in log.add(name) } })
            try await Self.waitUntil { executor.queuedJobCount == index + 1 }
        }
        releaseThread1.signal()
        for task in tasks { try await task.value }
        releaseThread0.signal()
        try await onThread0.value
        try await onThread1.value

        let order = log.events.filter { !["A", "B"].contains($0) && !$0.hasPrefix("make") }
        #expect(order == ["V1", "V2", "I1", "T1", "S1", "S2"])
    }

    @Test @concurrent func threadZeroNeverRunsSearchOrThumbnails() async throws {
        let executor = HayroExecutor(threadCount: 3)
        defer { executor.stop() }
        let make = Self.maker(Log())
        let lanes: [HayroExecutor.Lane] = (0..<80).map { HayroExecutor.Lane.allCases[$0 % 4] }
        let threads = try await withThrowingTaskGroup(of: (HayroExecutor.Lane, String).self) { group in
            for lane in lanes {
                group.addTask {
                    try await executor.run(lane, key: 1, make: make) { _ in
                        usleep(1000)
                        return (lane, Thread.current.name ?? "")
                    }
                }
            }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        #expect(threads.count == 80)
        #expect(threads.allSatisfy { $0.1.hasPrefix("hayro-") })
        #expect(!threads.contains { $0.0 >= .thumbnail && $0.1 == "hayro-0" })
        #expect(Set(threads.map(\.1)).isSubset(of: ["hayro-0", "hayro-1", "hayro-2"]))
    }

    @Test @concurrent func cancelledJobsThatHaveNotStartedNeverRun() async throws {
        let executor = HayroExecutor(threadCount: 2)
        defer { executor.stop() }
        let log = Log()
        let make = Self.maker(log)
        let release = DispatchSemaphore(value: 0)

        let low = Task.detached {
            try await executor.run(.search, key: 1, make: make) { _ in log.add("A"); release.wait() }
        }
        try await Self.waitUntil { log.events.contains("A") }
        let high = Task.detached {
            try await executor.run(.visible, key: 1, make: make) { _ in log.add("B"); release.wait() }
        }
        try await Self.waitUntil { log.events.contains("B") }

        let queued = Task.detached { try await executor.run(.search, key: 1, make: make) { _ in log.add("queued") } }
        try await Self.waitUntil { executor.queuedJobCount == 1 }
        queued.cancel()
        await #expect(throws: CancellationError.self) { try await queued.value }

        // Cancelled before it was submitted.
        let early = Task.detached { () async throws -> Void in
            while !Task.isCancelled { await Task.yield() }
            try await executor.run(.visible, key: 1, make: make) { _ in log.add("early") }
        }
        early.cancel()
        await #expect(throws: CancellationError.self) { try await early.value }

        release.signal()
        release.signal()
        try await high.value
        try await low.value
        // Anything still queued runs before this one on the same thread.
        try await executor.run(.search, key: 1, make: make) { _ in log.add("after") }
        #expect(!log.events.contains("queued"))
        #expect(!log.events.contains("early"))
        #expect(log.events.contains("after"))
    }

    @Test @concurrent func releaseDropsEachContextOnTheThreadThatMadeIt() async throws {
        let executor = HayroExecutor(threadCount: 3)
        defer { executor.stop() }
        let log = Log()
        let make = Self.maker(log, key: 7)
        let arrived = OSAllocatedUnfairLock(initialState: 0)
        // Holds a job until `count` jobs have arrived, so each one is on its
        // own thread.
        let barrier: @Sendable (Int) -> Void = { count in
            arrived.withLock { $0 += 1 }
            let deadline = Date.now.addingTimeInterval(10)
            while arrived.withLock({ $0 }) < count, Date.now < deadline { usleep(500) }
        }

        let searches = (0..<2).map { _ in
            Task.detached { try await executor.run(.search, key: 7, make: make) { _ in barrier(3) } }
        }
        try await Self.waitUntil { arrived.withLock { $0 } == 2 }
        try await executor.run(.visible, key: 7, make: make) { _ in barrier(3) }
        for task in searches { try await task.value }
        try await executor.run(.visible, key: 8, make: Self.maker(log, key: 8)) { _ in }

        let made = log.events.filter { $0.hasPrefix("make 7 ") }
        #expect(Set(made) == ["make 7 hayro-0", "make 7 hayro-1", "make 7 hayro-2"])

        executor.release(7)
        try await Self.waitUntil { log.events.filter { $0.hasPrefix("deinit 7 ") }.count == 3 }
        for event in log.events where event.hasPrefix("deinit 7 ") {
            // "deinit 7 <made on> <dropped on>"
            let parts = event.split(separator: " ")
            #expect(parts[2] == parts[3], "\(event)")
        }
        #expect(!log.events.contains { $0.hasPrefix("deinit 8 ") })

        // A later job makes a new context.
        try await executor.run(.visible, key: 7, make: make) { _ in }
        #expect(log.events.filter { $0.hasPrefix("make 7 ") }.count == 4)
    }

    @Test @concurrent func contextsAreMadeOncePerThreadAndTrimmedByKey() async throws {
        let executor = HayroExecutor(threadCount: 2)
        defer { executor.stop() }
        let log = Log()
        let make = Self.maker(log)
        for _ in 0..<20 {
            try await executor.run(.visible, key: 1, make: make) { _ in }
            try await executor.run(.interactive, key: 2, make: Self.maker(log, key: 2)) { _ in }
        }
        let made = log.events.filter { $0.hasPrefix("make") }
        #expect(made.count == Set(made).count, "one context per thread and key")
        #expect(made.count >= 2 && made.count <= 4)

        let made1 = made.filter { $0.hasPrefix("make 1 ") }.count
        let made2 = made.filter { $0.hasPrefix("make 2 ") }.count
        executor.trim(key: 1)
        try await Self.waitUntil { log.events.filter { $0.hasPrefix("trim 1 ") }.count == made1 }
        #expect(!log.events.contains { $0.hasPrefix("trim 2 ") })
        executor.trimAll()
        try await Self.waitUntil {
            log.events.filter { $0.hasPrefix("trim 1 ") }.count == 2 * made1
                && log.events.filter { $0.hasPrefix("trim 2 ") }.count == made2
        }
    }

    @Test @concurrent func errorsComeBackToTheCaller() async throws {
        let executor = HayroExecutor(threadCount: 2)
        defer { executor.stop() }
        let make = Self.maker(Log())
        await #expect(throws: Failure.self) {
            try await executor.run(.search, key: 1, make: { throw Failure() }) { _ in 1 }
        }
        await #expect(throws: Failure.self) {
            try await executor.run(.thumbnail, key: 1, make: make) { _ in throw Failure() }
        }
        #expect(throws: Failure.self) {
            try executor.runSync(.visible, key: 1, make: make) { _ in throw Failure() }
        }
        #expect(try executor.runSync(.visible, key: 1, make: make) { _ in 42 } == 42)
        #expect(try await executor.run(.search, key: 1, make: make) { _ in "ok" } == "ok")
    }

    /// A tile requested on the main thread must not wait for a search that
    /// keeps every other thread busy.
    @Test @concurrent func runSyncStaysFastWhileSearchFloodsTheQueue() async throws {
        let executor = HayroExecutor()
        defer { executor.stop() }
        let make = Self.maker(Log())
        // All on the main thread without suspending: other suites' main-actor
        // tests must not get in while the queue drains.
        let (flood, onMain, queued, elapsed, value) = try await MainActor.run {
            let flood = (0..<200).map { _ in
                Task.detached { try await executor.run(.search, key: 1, make: make) { _ in usleep(5000) } }
            }
            let deadline = Date.now.addingTimeInterval(10)
            while executor.queuedJobCount < 150, Date.now < deadline { usleep(100) }
            let queued = executor.queuedJobCount
            let clock = ContinuousClock()
            let start = clock.now
            let value = try executor.runSync(.visible, key: 1, make: make) { _ in 7 }
            return (flood, Thread.isMainThread, queued, clock.now - start, value)
        }
        #expect(onMain)
        #expect(queued >= 150, "the search jobs were queued")
        #expect(value == 7)
        #expect(elapsed < .milliseconds(50), "runSync took \(elapsed)")

        for task in flood { task.cancel() }
        for task in flood { _ = try? await task.value }
    }

    @Test func memoryPressureTrimsLiveObjects() {
        let executor = HayroExecutor(threadCount: 2)
        defer { executor.stop() }
        var first: Trimmed? = Trimmed()
        let second = Trimmed()
        executor.trimOnMemoryPressure(first!)
        executor.trimOnMemoryPressure(second)
        executor.handleMemoryPressure()
        #expect(first?.count == 1)
        #expect(second.count == 1)
        first = nil
        executor.handleMemoryPressure()
        #expect(second.count == 2)
    }

    // MARK: - Helpers

    private static func maker(_ log: Log, key: UInt64 = 1) -> @Sendable () throws -> any HayroExecutor.ThreadContext {
        { FakeContext(key: key, log: log) }
    }

    private static func waitUntil(timeout: Duration = .seconds(10),
                                  _ condition: @Sendable () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !condition() {
            guard clock.now < deadline else {
                Issue.record("timed out")
                throw Failure()
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }
}

private struct Failure: Error {}

/// Thread-safe event list.
nonisolated private final class Log: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: [String]())

    var events: [String] { state.withLock { $0 } }

    func add(_ event: String) {
        state.withLock { $0.append(event) }
    }
}

nonisolated private final class FakeContext: HayroExecutor.ThreadContext, @unchecked Sendable {
    let key: UInt64
    let thread: String
    let log: Log

    init(key: UInt64, log: Log) {
        self.key = key
        self.log = log
        thread = Thread.current.name ?? "?"
        log.add("make \(key) \(thread)")
    }

    func trim() {
        log.add("trim \(key) \(Thread.current.name ?? "?")")
    }

    deinit {
        log.add("deinit \(key) \(thread) \(Thread.current.name ?? "?")")
    }
}

nonisolated private final class Trimmed: HayroExecutor.Trimmable, @unchecked Sendable {
    private let trims = OSAllocatedUnfairLock(initialState: 0)
    var count: Int { trims.withLock { $0 } }

    func trim() {
        trims.withLock { $0 += 1 }
    }
}
