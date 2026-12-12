//
//  HayroExecutor.swift
//  NightPdf
//

import Foundation
import os

/// The threads that run hayro. Every call that interprets page content (tiles,
/// thumbnails, text, search) runs here, so each thread can keep one Rust
/// worker per document with warm caches, and visible tiles never wait behind
/// search.
///
/// Jobs run in strict lane priority, first in first out within a lane. Thread 0
/// takes only `visible` and `interactive` jobs, so a search flood can never
/// hold up a tile. Threads start on demand, with 4 MiB stacks.
nonisolated final class HayroExecutor: @unchecked Sendable {
    static let shared = HayroExecutor()

    nonisolated enum Lane: Int, Comparable, CaseIterable, Sendable {
        case visible, interactive, thumbnail, search

        static func < (lhs: Lane, rhs: Lane) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    /// One document's state on one executor thread (HayroDocument's worker).
    /// It is made, used, trimmed and dropped on that thread only.
    protocol ThreadContext: AnyObject {
        func trim()
    }

    /// Something that can give memory back when the system runs low.
    protocol Trimmable: AnyObject, Sendable {
        func trim()
    }

    static var defaultThreadCount: Int {
        max(2, min(6, ProcessInfo.processInfo.activeProcessorCount - 1))
    }

    let threadCount: Int

    // Everything below is guarded by `condition`, except `Worker.contexts`.
    private let condition = NSCondition()
    private var workers: [Worker] = []
    private var queues = [[Job]](repeating: [], count: Lane.allCases.count)
    private var heads = [Int](repeating: 0, count: Lane.allCases.count)
    private var isStopped = false

    private let pressure = OSAllocatedUnfairLock(initialState: Pressure())

    init(threadCount: Int = HayroExecutor.defaultThreadCount) {
        self.threadCount = max(2, threadCount)
    }

    /// Runs `body` on an executor thread with that thread's context for `key`,
    /// made by `make` the first time. A job cancelled before it starts never
    /// runs and throws `CancellationError`.
    func run<T: Sendable>(_ lane: Lane, key: UInt64,
                          make: @escaping @Sendable () throws -> any ThreadContext,
                          _ body: @escaping @Sendable (any ThreadContext) throws -> T) async throws -> T {
        let job = Job(lane: lane)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, any Error>) in
                submit(job, execute: { worker in
                    continuation.resume(with: Result { try body(worker.context(for: key, make: make)) })
                }, abandon: {
                    continuation.resume(throwing: CancellationError())
                })
            }
        } onCancel: {
            cancel(job)
        }
    }

    /// Like `run`, but blocks the calling thread until the job is done. Never
    /// call it from an executor thread: it could wait for itself.
    func runSync<T>(_ lane: Lane, key: UInt64,
                    make: @escaping @Sendable () throws -> any ThreadContext,
                    _ body: @Sendable (any ThreadContext) throws -> T) throws -> T {
        precondition(!Self.isExecutorThread, "HayroExecutor.runSync called on an executor thread")
        let box = ResultBox<T>()
        withoutActuallyEscaping(body) { body in
            let done = DispatchSemaphore(value: 0)
            let job = Job(lane: lane)
            job.finished = { done.signal() }
            submit(job, execute: { worker in
                box.result = Result { try body(worker.context(for: key, make: make)) }
            }, abandon: {})
            done.wait()
        }
        return try box.result!.get()
    }

    /// Drops `key`'s context on every thread, on that thread. Never blocks, so
    /// it is safe from a deinit on any thread.
    func release(_ key: UInt64) {
        broadcast { worker in
            let context = worker.contexts.removeValue(forKey: key)
            withExtendedLifetime(context) {}
        }
    }

    /// Trims `key`'s context on every thread.
    func trim(key: UInt64) {
        broadcast { $0.contexts[key]?.trim() }
    }

    /// Trims every context on every thread.
    func trimAll() {
        broadcast { worker in
            for context in worker.contexts.values { context.trim() }
        }
    }

    /// Calls `object.trim()` on memory pressure warnings for as long as the
    /// object lives.
    func trimOnMemoryPressure(_ object: any Trimmable) {
        pressure.withLock { state in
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
        let objects = pressure.withLock { $0.objects.compactMap(\.object) }
        for object in objects { object.trim() }
    }

    /// Jobs waiting for a thread (for tests).
    var queuedJobCount: Int {
        condition.withLock { zip(queues, heads).reduce(0) { $0 + $1.0.count - $1.1 } }
    }

    /// Lets the threads finish what is queued, drop their contexts and exit
    /// (for tests; the shared executor runs for the life of the app).
    func stop() {
        condition.withLock {
            isStopped = true
            condition.broadcast()
        }
    }

    // MARK: - Threads

    private static let threadKey = "NightPdf.HayroExecutor"

    static var isExecutorThread: Bool {
        Thread.current.threadDictionary[threadKey] != nil
    }

    private func submit(_ job: Job, execute: @escaping @Sendable (Worker) -> Void,
                        abandon: @escaping @Sendable () -> Void) {
        condition.lock()
        guard job.state == .pending else {
            // Cancelled before it was queued.
            condition.unlock()
            abandon()
            return
        }
        job.execute = execute
        job.abandon = abandon
        job.state = .queued
        queues[job.lane.rawValue].append(job)
        startThreadsIfNeeded()
        condition.broadcast()
        condition.unlock()
    }

    private func cancel(_ job: Job) {
        condition.lock()
        var execute: (@Sendable (Worker) -> Void)?
        var abandon: (@Sendable () -> Void)?
        if job.state == .pending || job.state == .queued {
            execute = job.execute
            abandon = job.abandon
            job.state = .cancelled
            job.execute = nil
            job.abandon = nil
        }
        condition.unlock()
        // What the job captured may hold the last reference to a document,
        // whose deinit calls `release`: let it go outside the lock.
        withExtendedLifetime(execute) {}
        abandon?()
    }

    private func broadcast(_ task: @escaping @Sendable (Worker) -> Void) {
        condition.withLock {
            for worker in workers { worker.control.append(task) }
            condition.broadcast()
        }
    }

    /// Starts threads while queued jobs outnumber the idle threads that may
    /// take them. Called with the lock held.
    private func startThreadsIfNeeded() {
        while workers.count < threadCount {
            let queued = Lane.allCases.map { queues[$0.rawValue].count - heads[$0.rawValue] }
            let high = queued[Lane.visible.rawValue] + queued[Lane.interactive.rawValue]
            let low = queued[Lane.thumbnail.rawValue] + queued[Lane.search.rawValue]
            let idleFirst = workers.first?.isIdle == true ? 1 : 0
            let idleOthers = workers.dropFirst().filter(\.isIdle).count
            guard workers.isEmpty || low > idleOthers || high + low > idleFirst + idleOthers else { return }

            let worker = Worker(index: workers.count)
            workers.append(worker)
            let thread = Thread { [self] in loop(worker) }
            thread.name = "hayro-\(worker.index)"
            thread.stackSize = 4 << 20
            thread.qualityOfService = .userInitiated
            thread.start()
        }
    }

    private func loop(_ worker: Worker) {
        Thread.current.threadDictionary[Self.threadKey] = true
        condition.lock()
        while true {
            if !worker.control.isEmpty {
                let task = worker.control.removeFirst()
                worker.isIdle = false
                condition.unlock()
                task(worker)
                condition.lock()
            } else if let job = nextJob(for: worker) {
                worker.isIdle = false
                condition.unlock()
                perform(job, on: worker)
                job.finished?()
                condition.lock()
            } else if isStopped {
                condition.unlock()
                worker.contexts.removeAll()
                return
            } else {
                worker.isIdle = true
                condition.wait()
            }
        }
    }

    /// Kept out of line so the job's closure (and what it captured) is gone
    /// before `finished` wakes a `runSync` caller.
    @inline(never)
    private func perform(_ job: Job, on worker: Worker) {
        guard let execute = job.execute else { return }
        job.execute = nil
        execute(worker)
    }

    /// Takes the highest-priority job this thread may run. Called with the
    /// lock held.
    private func nextJob(for worker: Worker) -> Job? {
        let lanes: [Lane] = worker.index == 0 ? [.visible, .interactive] : Lane.allCases
        for lane in lanes {
            let i = lane.rawValue
            while heads[i] < queues[i].count {
                let job = queues[i][heads[i]]
                heads[i] += 1
                if heads[i] == queues[i].count {
                    queues[i].removeAll(keepingCapacity: true)
                    heads[i] = 0
                } else if heads[i] >= 64 && heads[i] * 2 >= queues[i].count {
                    queues[i].removeFirst(heads[i])
                    heads[i] = 0
                }
                guard job.state == .queued else { continue }
                job.state = .running
                job.abandon = nil
                return job
            }
        }
        return nil
    }

    // MARK: - Types

    private final class Worker: @unchecked Sendable {
        let index: Int
        /// Touched only by this worker's own thread.
        var contexts: [UInt64: any ThreadContext] = [:]
        var control: [@Sendable (Worker) -> Void] = []
        var isIdle = true

        init(index: Int) {
            self.index = index
        }

        func context(for key: UInt64, make: () throws -> any ThreadContext) rethrows -> any ThreadContext {
            if let context = contexts[key] { return context }
            let context = try make()
            contexts[key] = context
            return context
        }
    }

    private final class Job: @unchecked Sendable {
        enum State { case pending, queued, running, cancelled }

        let lane: Lane
        var state = State.pending
        var execute: (@Sendable (Worker) -> Void)?
        var abandon: (@Sendable () -> Void)?
        var finished: (@Sendable () -> Void)?

        init(lane: Lane) {
            self.lane = lane
        }
    }

    private final class ResultBox<T>: @unchecked Sendable {
        var result: Result<T, any Error>?
    }

    private struct WeakTrimmable {
        weak var object: (any Trimmable)?
    }

    private struct Pressure: @unchecked Sendable {
        var objects: [WeakTrimmable] = []
        var source: (any DispatchSourceMemoryPressure)?
    }
}
