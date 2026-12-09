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
}
