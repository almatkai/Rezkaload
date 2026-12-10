import XCTest
import AVFoundation
@testable import RezkaloadCore

@MainActor
final class RoomAwarePlayerTests: XCTestCase {
    func testRemoteTransportDoesNotEchoAndRatePlayIsRouted() async {
        let player = RoomAwarePlayer()
        var actions: [String] = []
        player.roomControl = { action, _ in actions.append(action) }
        player.remotePause(); player.remoteRate(0)
        XCTAssertTrue(actions.isEmpty)
        player.rate = 1
        XCTAssertEqual(actions, ["play"])
        player.pause()
        XCTAssertEqual(actions, ["play", "pause"])
        player.defaultRate = 1.5
        XCTAssertEqual(actions.last, "rate")
        XCTAssertEqual(player.rate, 0)
    }
    func testScrubSurvivesSameGenerationRevisionChange() async {
        let player = RoomAwarePlayer(), generation = UUID()
        var seeks: [Double] = [], completions: [Bool] = []
        player.roomControl = { action, value in if action == "seek", let value { seeks.append(value) } }
        player.tagRemote(generation: generation, revision: 1)
        player.seek(to: CMTime(seconds: 30, preferredTimescale: 600)) { completions.append($0) }
        player.tagRemote(generation: generation, revision: 2)
        try? await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(seeks, [30]); XCTAssertEqual(completions, [false])
    }
    func testSupersededScrubCompletesOnceAndFinalPositionIsSent() async {
        let player = RoomAwarePlayer()
        var seeks: [Double] = [], first: [Bool] = [], last: [Bool] = []
        player.roomControl = { action, value in if action == "seek", let value { seeks.append(value) } }
        player.seek(to: CMTime(seconds: 10, preferredTimescale: 600)) { first.append($0) }
        player.seek(to: CMTime(seconds: 20, preferredTimescale: 600)) { last.append($0) }
        XCTAssertEqual(first, [false]); XCTAssertTrue(last.isEmpty)
        try? await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(seeks, [20]); XCTAssertEqual(first, [false]); XCTAssertEqual(last, [false])
    }
    func testGenerationChangeCancelsScrubAndCompletesOnce() async {
        let player = RoomAwarePlayer()
        var seeks: [Double] = [], completions: [Bool] = []
        player.roomControl = { action, value in if action == "seek", let value { seeks.append(value) } }
        player.seek(to: CMTime(seconds: 30, preferredTimescale: 600)) { completions.append($0) }
        player.tagRemote(generation: UUID(), revision: 1)
        XCTAssertEqual(completions, [false])
        try? await Task.sleep(for: .milliseconds(350))
        XCTAssertTrue(seeks.isEmpty); XCTAssertEqual(completions, [false])
    }

    func testStallNotificationIsTrackedAndClearedByTheNextRemoteStart() async throws {
        let player = RoomAwarePlayer(playerItem: AVPlayerItem(url: URL(fileURLWithPath: "/dev/null")))
        var actions: [String] = []
        player.roomControl = { action, _ in actions.append(action) }
        NotificationCenter.default.post(name: .AVPlayerItemPlaybackStalled, object: player.currentItem)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNotNil(player.stalledAt, "a stall is remembered so a rate drop to 0 is not routed as a user pause")
        player.remoteRate(1)
        XCTAssertNil(player.stalledAt)
        XCTAssertTrue(actions.isEmpty)
    }
    func testHostTimeStartBeginsAtTheSharedInstantWithoutEchoingARoomCommand() async throws {
        let ffmpeg = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first { FileManager.default.isExecutableFile(atPath: $0) }
        guard let ffmpeg else { throw XCTSkip("ffmpeg is not installed") }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        process.arguments = ["-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30", "-t", "5", "-pix_fmt", "yuv420p", file.path]
        try process.run(); process.waitUntilExit()
        let player = RoomAwarePlayer(url: file)
        player.automaticallyWaitsToMinimizeStalling = false
        var actions: [String] = []
        player.roomControl = { action, _ in actions.append(action) }
        for _ in 0..<50 where player.currentItem?.status != .readyToPlay { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(player.currentItem?.status, .readyToPlay)
        let host = CMTimeAdd(CMClockGetTime(CMClockGetHostTimeClock()), CMTime(seconds: 0.4, preferredTimescale: 1_000_000_000))
        XCTAssertTrue(player.remoteStart(rate: 1, atHostTime: host))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertLessThan(player.currentTime().seconds, 0.05, "does not start before the shared instant")
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(player.currentTime().seconds, 0.4, accuracy: 0.1, "started at the shared instant")
        XCTAssertTrue(actions.isEmpty, "a remote start is never echoed as a user command")
        player.automaticallyWaitsToMinimizeStalling = true
        XCTAssertFalse(player.remoteStart(rate: 1, atHostTime: host), "refuses instead of raising when AVFoundation waiting is on")
    }
    private func testMovie(seconds: Int = 8) throws -> URL {
        let ffmpeg = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first { FileManager.default.isExecutableFile(atPath: $0) }
        guard let ffmpeg else { throw XCTSkip("ffmpeg is not installed") }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        process.arguments = ["-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30", "-t", "\(seconds)", "-pix_fmt", "yuv420p", file.path]
        try process.run(); process.waitUntilExit()
        return file
    }
    func testPrerolledStartShowsTheExactRoomFrameAtTheSharedInstant() async throws {
        let file = try testMovie(); defer { try? FileManager.default.removeItem(at: file) }
        let player = RoomAwarePlayer(url: file)
        player.automaticallyWaitsToMinimizeStalling = false
        var actions: [String] = []
        player.roomControl = { action, _ in actions.append(action) }
        for _ in 0..<50 where player.currentItem?.status != .readyToPlay || player.status != .readyToPlay { try await Task.sleep(for: .milliseconds(50)) }
        // Paused a little off the room position, as after a pause; the start must still land on 2.0.
        _ = await withCheckedContinuation { continuation in player.remoteSeek(to: CMTime(seconds: 1.7, preferredTimescale: 600)) { continuation.resume(returning: $0) } }
        let prerolled = await withCheckedContinuation { continuation in player.remotePreroll(rate: 1) { continuation.resume(returning: $0) } }
        XCTAssertTrue(prerolled)
        let host = CMTimeAdd(CMClockGetTime(CMClockGetHostTimeClock()), CMTime(seconds: 0.3, preferredTimescale: 1_000_000_000))
        XCTAssertTrue(player.remoteStart(rate: 1, itemTime: 2.0, atHostTime: host))
        try await Task.sleep(for: .milliseconds(1_300))
        XCTAssertEqual(player.currentTime().seconds, 3.0, accuracy: 0.08, "starts on the room frame and keeps up without stalling")
        XCTAssertTrue(actions.isEmpty, "a remote start is never echoed as a user command: \(actions)")
    }
    func testAVFoundationTimeJumpsNeverBecomeARoomSeek() async throws {
        let file = try testMovie(); defer { try? FileManager.default.removeItem(at: file) }
        let player = RoomAwarePlayer(url: file)
        player.automaticallyWaitsToMinimizeStalling = false
        var actions: [(String, Double?)] = []
        player.roomControl = { action, value in actions.append((action, value)) }
        for _ in 0..<50 where player.currentItem?.status != .readyToPlay { try await Task.sleep(for: .milliseconds(50)) }
        player.remoteRate(1)
        try await Task.sleep(for: .milliseconds(300))
        // A jump notification around a room operation, and a small drift, are AVFoundation's own.
        NotificationCenter.default.post(name: .AVPlayerItemTimeJumped, object: player.currentItem)
        try await Task.sleep(for: .milliseconds(1_700))
        NotificationCenter.default.post(name: .AVPlayerItemTimeJumped, object: player.currentItem)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(actions.isEmpty, "no room seek for AVFoundation's own jumps: \(actions)")
        // A real skip (AVKit seeking the item directly) is still shared with the room.
        await player.currentItem?.seek(to: CMTime(seconds: 6, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(actions.last?.0, "seek")
        XCTAssertEqual(actions.last?.1 ?? 0, 6, accuracy: 0.2)
    }
}
