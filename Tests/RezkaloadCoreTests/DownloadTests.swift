import XCTest
@testable import RezkaloadCore

final class DownloadTests: XCTestCase {
    private func server() throws -> URL {
        guard let value = ProcessInfo.processInfo.environment["REZKALOAD_TEST_SERVER"] else {
            throw XCTSkip("Start scripts/test-download-server.py and set REZKALOAD_TEST_SERVER.")
        }
        return try HTTPClient.webURL(value)
    }
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private func quality(_ path: String, base: URL) throws -> VideoQuality {
        VideoQuality(url: try HTTPClient.webURL(path, relativeTo: base), width: 1280, height: 720, bandwidth: 42)
    }

    func testRedirectsOrderedSegmentsAndSelectedAudioSuffix() async throws {
        let base = try server(), destination = try folder()
        defer { try? FileManager.default.removeItem(at: destination) }
        let http = HTTPClient()
        let master = try await http.document(HTTPClient.webURL("/master.m3u8", relativeTo: base))
        XCTAssertTrue(master.url.path.hasPrefix("/cdn/"))
        let variants = try HLSParser.qualities(master.text, url: master.url)
        XCTAssertEqual(variants.first?.url.path, "/cdn/media-v1-a4.m3u8")
        let output = try await HLSDownloader(http: http).download(quality: XCTUnwrap(variants.first), referer: base,
                                                                directory: destination, name: "Movie", parallelism: 2) { _ in }
        let bytes = try Data(contentsOf: output)
        XCTAssertEqual(bytes.count, 752)
        XCTAssertEqual(bytes[1], 1)
        XCTAssertEqual(bytes[377], 2)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), ["Movie.ts"])
    }

    func testMissingSegmentFailsAndCleansPartial() async throws {
        let base = try server(), destination = try folder()
        defer { try? FileManager.default.removeItem(at: destination) }
        do {
            _ = try await HLSDownloader().download(quality: quality("/failure.m3u8", base: base), referer: base,
                                                  directory: destination, name: "Movie", parallelism: 2) { _ in }
            XCTFail("A 404 must not mark an incomplete video completed")
        } catch {
            XCTAssertEqual((error as? HTTPStatusFailure)?.code, 404)
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
    }

    func testUnrequestedPartialResponseFails() async throws {
        let base = try server(), destination = try folder()
        defer { try? FileManager.default.removeItem(at: destination) }
        do {
            _ = try await HLSDownloader().download(quality: quality("/partial.m3u8", base: base), referer: base,
                                                  directory: destination, name: "Movie", parallelism: 2) { _ in }
            XCTFail("Unrequested 206 must not publish an incomplete segment")
        } catch { XCTAssertEqual((error as? HTTPStatusFailure)?.code, 206) }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
    }

    func testHTMLDisguisedAsVideoFails() async throws {
        let base = try server(), destination = try folder()
        defer { try? FileManager.default.removeItem(at: destination) }
        do {
            _ = try await HLSDownloader().download(quality: quality("/invalid.m3u8", base: base), referer: base,
                                                  directory: destination, name: "Movie", parallelism: 2) { _ in }
            XCTFail("HTML must not be saved as a video")
        } catch { XCTAssertTrue(error.localizedDescription.contains("MPEG-TS")) }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
    }

    func testCancellationCleansPartialAndDoesNotPublish() async throws {
        let base = try server(), destination = try folder()
        defer { try? FileManager.default.removeItem(at: destination) }
        let selected = try quality("/cancel.m3u8", base: base)
        let task = Task {
            try await HLSDownloader().download(quality: selected, referer: base, directory: destination,
                                               name: "Movie", parallelism: 2) { _ in }
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled job must not publish") }
        catch { XCTAssertTrue(error is CancellationError || (error as? URLError)?.code == .cancelled) }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
    }

    func testResumeContinuesFromCheckpointWithSameSegments() async throws {
        let base = try server(), destination = try folder()
        defer { try? FileManager.default.removeItem(at: destination) }
        let selected = try quality("/cdn/media-v1-a4.m3u8", base: base)
        let partial = destination.appendingPathComponent("job.partial")
        // A first run that stops after segment 1 (marker 9 proves it is not re-fetched),
        // plus stray bytes from an interrupted append that must be truncated.
        try (Data([0x47, 9]) + Data(count: 186) + Data([0x47, 9]) + Data(count: 186) + Data([1, 2, 3])).write(to: partial)
        let document = try await HTTPClient().document(selected.url)
        let fingerprint = try HLSParser.media(document.text, url: document.url).fingerprint
        let checkpoint = ResumeState(fingerprint: fingerprint, segmentsDone: 1, bytesDone: 376)
        let reports = Reports()
        try await HLSDownloader().download(quality: selected, referer: base, partial: partial, resume: checkpoint,
                                           parallelism: 2) { reports.add($0) }
        let bytes = try Data(contentsOf: partial)
        XCTAssertEqual(bytes.count, 752)
        XCTAssertEqual(bytes[1], 9)
        XCTAssertEqual(bytes[377], 2)
        XCTAssertEqual(reports.values.first?.segmentsDone, 1)
        XCTAssertEqual(reports.values.last?.resume, ResumeState(fingerprint: fingerprint, segmentsDone: 2, bytesDone: 752))

        // A different segment list never mixes old bytes into the new file.
        let stale = ResumeState(fingerprint: "other", segmentsDone: 1, bytesDone: 376)
        try await HLSDownloader().download(quality: selected, referer: base, partial: partial, resume: stale,
                                           parallelism: 2) { _ in }
        let restarted = try Data(contentsOf: partial)
        XCTAssertEqual(restarted.count, 752)
        XCTAssertEqual(restarted[1], 1)
    }

    func testFailedResumableDownloadKeepsCheckpointedPartial() async throws {
        let base = try server(), destination = try folder()
        defer { try? FileManager.default.removeItem(at: destination) }
        let partial = destination.appendingPathComponent("job.partial")
        let reports = Reports()
        do {
            try await HLSDownloader().download(quality: quality("/failure.m3u8", base: base), referer: base, partial: partial,
                                               resume: nil, parallelism: 1) { reports.add($0) }
            XCTFail("A 404 must fail")
        } catch { XCTAssertEqual((error as? HTTPStatusFailure)?.code, 404) }
        let last = try XCTUnwrap(reports.values.last)
        XCTAssertEqual(last.segmentsDone, 1)
        XCTAssertEqual(try Data(contentsOf: partial).count, Int(last.bytesDone))
    }
}

private final class Reports: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [DownloadProgress] = []
    func add(_ value: DownloadProgress) { lock.lock(); stored.append(value); lock.unlock() }
    var values: [DownloadProgress] { lock.lock(); defer { lock.unlock() }; return stored }
}
