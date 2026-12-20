import AVFoundation
import XCTest
@testable import RezkaloadCore

final class SplitTrackTests: XCTestCase {
    func testBothTracksResumeAfterTheVideoURLExpires() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let a = directory.appendingPathComponent("job.partial.audio")
        let v = directory.appendingPathComponent("job.partial")
        let referer = URL(string: "https://api.datavex.ws/embed/movie/1")!
        let budget = DownloadRequestBudget(1)
        let downloader = HLSDownloader(http: CollapsTestHTTP.client { request in
            XCTAssertNil(request.value(forHTTPHeaderField: "Origin"))
            guard let url = request.url, let token = url.query else { return (404, Data([1])) }
            switch url.path {
            case "/audio.m3u8": return (200, Self.playlist(prefix: "a", durations: [4, 4, 4, 5], token: token))
            case "/video.m3u8": return (200, Self.playlist(prefix: "v", durations: [6, 6, 5], token: token))
            case "/v2.ts" where token == "old": return (403, Data([1]))
            default:
                if ["/a0.ts", "/v0.ts"].contains(url.path) ||
                    (token == "new" && ["/a1.ts", "/a2.ts", "/a3.ts", "/v1.ts"].contains(url.path)) {
                    XCTFail("Skipped and already checkpointed segments must not be requested: \(url.path)")
                    return (404, Data([1]))
                }
                let segment = UInt8(url.deletingPathExtension().lastPathComponent.dropFirst()) ?? 0
                let packet = Data([0x47, segment]) + Data(count: 186)
                return (200, packet + packet)
            }
        })
        func quality(_ token: String) -> VideoQuality {
            VideoQuality(url: URL(string: "https://cdn.example/video.m3u8?\(token)")!, width: 640, height: 360, bandwidth: 650_000,
                         audioURL: URL(string: "https://cdn.example/audio.m3u8?\(token)")!)
        }
        let initial = TrackReports()
        do {
            _ = try await downloader.downloadTracks(quality: quality("old"), referer: referer,
                partial: v, audioPartial: a, resume: nil, audioResume: nil, scratchDirectory: directory,
                budget: budget, startTime: 10) { await initial.add($0) }
            XCTFail("Expected the video segment to expire")
        } catch let status as HTTPStatusFailure { XCTAssertEqual(status.code, 403) }
        let initialReports = await initial.values
        let savedAudio = try XCTUnwrap(initialReports.last { $0.track == .audio }?.checkpoint.resume)
        let savedVideo = try XCTUnwrap(initialReports.last { $0.track == .video }?.checkpoint.resume)
        XCTAssertEqual(savedAudio.firstSegment, 1) // covering 6 s video start, not the original 10 s request
        XCTAssertEqual(savedAudio.segmentsDone, 4)
        XCTAssertEqual(savedVideo.firstSegment, 1)
        XCTAssertEqual(savedVideo.segmentsDone, 2)
        XCTAssertEqual(try Data(contentsOf: a).count, 3 * 376)
        XCTAssertEqual(try Data(contentsOf: v).count, 376)

        let resumed = TrackReports()
        let start = try await downloader.downloadTracks(quality: quality("new"), referer: referer,
            partial: v, audioPartial: a, resume: savedVideo, audioResume: savedAudio, scratchDirectory: directory,
            budget: budget, startTime: 10) { await resumed.add($0) }
        XCTAssertEqual(start, 6)
        XCTAssertEqual(try Data(contentsOf: a).count, 3 * 376)
        XCTAssertEqual(try Data(contentsOf: v).count, 2 * 376)
        let reports = await resumed.values
        XCTAssertEqual(reports.last?.fraction, 1)
        XCTAssertEqual(reports.map(\.fraction), reports.map(\.fraction).sorted())
        XCTAssertEqual(reports.last?.bytesDone, 5 * 376)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)), [a.lastPathComponent, v.lastPathComponent])
    }

    // The fixtures are generated with ffmpeg: 64×48 testsrc2 (12 fps, 1.5 s,
    // H.264 with TS timestamp offset 0.35 s) and a 440 Hz sine (48 kHz, 2.2 s,
    // AAC at 32 kbps). Both streams use PID 0x100 in their respective TS files.
    func testSeparateTSTracksRemuxWithoutChangingTheirClock() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appendingPathComponent("split.mp4")
        let video = try fixture("split-video")
        let audio = try fixture("split-audio")
        try await MP4Remuxer.remux(video, audio: audio, to: output)
        let asset = AVURLAsset(url: output)
        let videos = try await asset.loadTracks(withMediaType: .video)
        let audios = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(videos.count, 1)
        XCTAssertEqual(audios.count, 1)
        let videoRange = try await XCTUnwrap(videos.first).load(.timeRange)
        let audioRange = try await XCTUnwrap(audios.first).load(.timeRange)
        XCTAssertEqual(videoRange.duration.seconds, 1.5, accuracy: 0.05)
        XCTAssertEqual(audioRange.duration.seconds, 1.5, accuracy: 0.05)
        XCTAssertEqual(audioRange.start.seconds, videoRange.start.seconds, accuracy: 0.025)
    }

    func testRemuxRejectsMissingAudioAndKeepsPartials() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appendingPathComponent("silent.mp4")
        let video = try fixture("split-video")
        do {
            try await MP4Remuxer.remux(video, audio: video, to: output)
            XCTFail("A missing requested audio track must not produce a video-only MP4")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("AAC"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: video.path))
    }

    func testOldHistoryAndSeparateAudioCheckpointRoundTrip() throws {
        let legacy = Data(#"{"fingerprint":"abc","segmentsDone":3,"bytesDone":500}"#.utf8)
        let video = try JSONDecoder().decode(ResumeState.self, from: legacy)
        XCTAssertNil(video.firstSegment)
        var item = DownloadItem(url: "https://cdn.example/master.m3u8", movieName: "Test", directoryURL: .temporaryDirectory)
        item.resume = video
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        XCTAssertNil(try decoder.decode(DownloadItem.self, from: encoder.encode(item)).audioResume)
        item.audioResume = ResumeState(fingerprint: "def", segmentsDone: 4, bytesDone: 250, firstSegment: 1)
        let resumed = try decoder.decode(DownloadItem.self, from: encoder.encode(item))
        XCTAssertEqual(resumed.audioResume, item.audioResume)
        XCTAssertEqual(resumed.resume, video)
    }

    private static func playlist(prefix: String, durations: [Int], token: String) -> Data {
        let segments = durations.enumerated().map { "#EXTINF:\($0.element),\n\(prefix)\($0.offset).ts?\(token)" }
        return Data((["#EXTM3U"] + segments + ["#EXT-X-ENDLIST"]).joined(separator: "\n").utf8)
    }

    private func fixture(_ name: String) throws -> URL {
        try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "ts", subdirectory: "Fixtures"))
    }

    private func temporaryDirectory() throws -> URL {
        let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

private actor TrackReports {
    private(set) var values: [TrackDownloadProgress] = []
    func add(_ value: TrackDownloadProgress) { values.append(value) }
}
