import XCTest
@testable import RezkaloadCore

final class CacheTests: XCTestCase {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func testCountsChunksPartialAndConversionWithoutPublishedVideosOrDoubleCounting() throws {
        let base = try folder()
        defer { try? FileManager.default.removeItem(at: base) }
        let cache = DownloadCache(root: base.appendingPathComponent("cache"))
        let id = UUID()
        let scratch = cache.chunksDirectory(for: id)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        try Data(count: 11).write(to: scratch.appendingPathComponent("segment.ts"))
        let working = cache.workingFiles(for: id, outputDirectory: base)
        try Data(count: 20).write(to: working[0])
        try Data(count: 7).write(to: working[1])
        try Data(count: 100).write(to: base.appendingPathComponent("Published.mp4"))
        try Data(count: 200).write(to: base.appendingPathComponent("Unrelated.partial"))
        let usage = cache.usage(additionalFiles: working + working + [scratch.appendingPathComponent("segment.ts")])
        XCTAssertEqual(usage.bytes, 38)
        XCTAssertTrue(usage.unavailablePaths.isEmpty)
    }

    func testDeleteRemovesOnlyChosenJobAndIsIdempotent() throws {
        let base = try folder()
        defer { try? FileManager.default.removeItem(at: base) }
        let cache = DownloadCache(root: base.appendingPathComponent("cache"))
        let first = UUID(), second = UUID()
        for id in [first, second] {
            let scratch = cache.chunksDirectory(for: id)
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            try Data(count: 10).write(to: scratch.appendingPathComponent("segment.ts"))
            for path in cache.workingFiles(for: id, outputDirectory: base) { try Data(count: 20).write(to: path) }
        }
        let video = base.appendingPathComponent("Published.mp4")
        let subtitle = base.appendingPathComponent(".Published.eng.srt")
        try Data(count: 100).write(to: video)
        try Data(count: 10).write(to: subtitle)
        try cache.remove(for: first, outputDirectory: base)
        try cache.remove(for: first, outputDirectory: base)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.chunksDirectory(for: first).path))
        XCTAssertTrue(cache.workingFiles(for: first, outputDirectory: base).allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertEqual(cache.usage(additionalFiles: cache.workingFiles(for: second, outputDirectory: base)).bytes, 50)
        XCTAssertTrue(FileManager.default.fileExists(atPath: video.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: subtitle.path))
    }

    func testSymlinkDoesNotCountOrDeleteUnrelatedData() throws {
        let base = try folder()
        defer { try? FileManager.default.removeItem(at: base) }
        let cache = DownloadCache(root: base.appendingPathComponent("cache"))
        let id = UUID()
        let scratch = cache.chunksDirectory(for: id)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let outside = base.appendingPathComponent("Keep.txt")
        try Data(count: 1234).write(to: outside)
        try FileManager.default.createSymbolicLink(at: scratch.appendingPathComponent("link"), withDestinationURL: outside)
        XCTAssertEqual(cache.usage(additionalFiles: []).bytes, 0)
        try cache.remove(for: id, outputDirectory: base)
        XCTAssertEqual(try Data(contentsOf: outside).count, 1234)
    }

    func testMissingCacheAndPartialCountAsZero() {
        let cache = DownloadCache(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let usage = cache.usage(additionalFiles: [cache.root.appendingPathComponent("missing.partial")])
        XCTAssertEqual(usage.bytes, 0)
        XCTAssertTrue(usage.unavailablePaths.isEmpty)
    }

    func testCleanupFailureIsReportedInsteadOfSilentlyDiscardingData() throws {
        let base = try folder()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: base.path)
            try? FileManager.default.removeItem(at: base)
        }
        let id = UUID()
        let cache = DownloadCache(root: base.appendingPathComponent("cache"))
        let partial = cache.workingFiles(for: id, outputDirectory: base)[0]
        try Data(count: 20).write(to: partial)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: base.path)
        XCTAssertThrowsError(try cache.remove(for: id, outputDirectory: base))
        XCTAssertTrue(FileManager.default.fileExists(atPath: partial.path))
    }
}
