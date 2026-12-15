//
//  ReadingPositionsTests.swift
//  NightPdfTests
//

import Foundation
import Testing
@testable import NightPdf

/// Each test runs against a throwaway defaults suite of its own, so the app's
/// own positions are untouched.
struct ReadingPositionsTests {
    /// Runs `body` with `ReadingPositions` reading and writing a fresh suite.
    static func withTestDefaults<T>(_ name: String = #function,
                                    _ body: () async throws -> T) async rethrows -> T {
        let suiteName = "NightPdfTests.\(name)"
        UserDefaults().removePersistentDomain(forName: suiteName)
        defer { UserDefaults().removePersistentDomain(forName: suiteName) }
        return try await ReadingPositions.$suiteName.withValue(suiteName, operation: body)
    }

    @Test func savesAndReads() async throws {
        try await Self.withTestDefaults {
            ReadingPositions.save(.init(pageIndex: 4, point: CGPoint(x: 12, y: 340)), for: "/a.pdf")
            ReadingPositions.save(.init(pageIndex: 7, point: nil), for: "/b.pdf")

            let a = try #require(ReadingPositions.position(for: "/a.pdf"))
            #expect(a.pageIndex == 4)
            #expect(a.point == CGPoint(x: 12, y: 340))
            let b = try #require(ReadingPositions.position(for: "/b.pdf"))
            #expect(b.pageIndex == 7)
            #expect(b.point == nil)
            #expect(ReadingPositions.position(for: "/never-opened.pdf") == nil)
        }
    }

    @Test func dropsLeastRecentlyRead() async {
        await Self.withTestDefaults {
            ReadingPositions.save(.init(pageIndex: 1, point: nil), for: "/oldest.pdf")
            try? await Task.sleep(for: .milliseconds(10))   // so it's strictly the oldest
            for index in 1...ReadingPositions.limit {
                ReadingPositions.save(.init(pageIndex: index, point: nil), for: "/\(index).pdf")
            }

            let stored = ReadingPositions.defaults.dictionary(forKey: "readingPositions")
            #expect(stored?.count == ReadingPositions.limit)
            #expect(ReadingPositions.position(for: "/oldest.pdf") == nil)
            #expect(ReadingPositions.position(for: "/1.pdf")?.pageIndex == 1)
            #expect(ReadingPositions.position(for: "/\(ReadingPositions.limit).pdf")?.pageIndex
                    == ReadingPositions.limit)
        }
    }
}
