//
//  FileWatcherTests.swift
//  NightPdfTests
//

import Foundation
import os
import Testing
@testable import NightPdf

/// The file watcher on real files in a temporary folder: writes in place,
/// a file renamed over the old one (how most tools save), and a burst of
/// writes reported once it settles.
@Suite(.serialized, .timeLimit(.minutes(1)))
nonisolated struct FileWatcherTests {
    /// Counts the changes reported for a file until stopped.
    nonisolated final class Recorder: Sendable {
        private let count = OSAllocatedUnfairLock(initialState: 0)
        private let task: Task<Void, Never>

        init(_ url: URL) async throws {
            let count = count
            task = Task {
                for await _ in FileWatcher.changes(at: url) { count.withLock { $0 += 1 } }
            }
            // The watcher arms itself on its own queue.
            try await Task.sleep(for: .seconds(1))
        }

        var changes: Int { count.withLock { $0 } }

        /// Waits up to 20 s for `changes` to reach `expected`, then a little
        /// longer for any extra one.
        func wait(for expected: Int) async throws -> Int {
            let deadline = ContinuousClock.now + .seconds(20)
            while changes < expected && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            try await Task.sleep(for: FileWatcher.settleDelay + .milliseconds(200))
            return changes
        }

        func stop() { task.cancel() }
    }

    private static func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "FileWatcherTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func aWriteInPlaceIsReportedOnce() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "paper.pdf")
        try Data("one".utf8).write(to: file)
        let recorder = try await Recorder(file)
        defer { recorder.stop() }
        #expect(recorder.changes == 0, "starting reports nothing")

        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(" two".utf8))
        try handle.close()
        #expect(try await recorder.wait(for: 1) == 1)
    }

    /// Saved by writing a new file and renaming it over the old one; the
    /// watcher follows the new file, so later writes are seen too.
    @Test func aFileRenamedOverTheOldOneIsReportedAndFollowed() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "paper.pdf")
        try Data("one".utf8).write(to: file)
        let recorder = try await Recorder(file)
        defer { recorder.stop() }

        let temporary = folder.appending(path: "paper.pdf.tmp")
        try Data("one two".utf8).write(to: temporary)
        #expect(rename(temporary.path(percentEncoded: false), file.path(percentEncoded: false)) == 0)
        #expect(try await recorder.wait(for: 1) == 1)

        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(" three".utf8))
        try handle.close()
        #expect(try await recorder.wait(for: 2) == 2, "a write to the new file")
    }

    /// A build writing in several steps is reported once, after it settles.
    @Test func aBurstOfWritesIsReportedOnceSettled() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "paper.pdf")
        try Data("one".utf8).write(to: file)
        let recorder = try await Recorder(file)
        defer { recorder.stop() }

        let handle = try FileHandle(forWritingTo: file)
        // A pause past the settle delay (a busy machine) is a pause, not a burst.
        var quiet = false
        for step in 0..<3 {
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(" step \(step)".utf8))
            let written = ContinuousClock.now
            try await Task.sleep(for: .milliseconds(50))
            let changes = recorder.changes
            if ContinuousClock.now - written < FileWatcher.settleDelay {
                #expect(changes == 0 || quiet, "not while it's still being written")
            } else {
                quiet = true
            }
        }
        try handle.close()
        let reported = try await recorder.wait(for: 1)
        #expect(reported == 1 || (quiet && reported > 1))
    }
}
