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
    func testScrubsCoalesceAndRevisionInvalidatesPendingIntent() async {
        let player = RoomAwarePlayer()
        var seeks: [Double] = []
        player.roomControl = { action, value in if action == "seek", let value { seeks.append(value) } }
        player.seek(to: CMTime(seconds: 10, preferredTimescale: 600), completionHandler: { _ in })
        player.seek(to: CMTime(seconds: 20, preferredTimescale: 600), completionHandler: { _ in })
        try? await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(seeks, [20])
        player.seek(to: CMTime(seconds: 30, preferredTimescale: 600), completionHandler: { _ in })
        player.tagRemote(generation: UUID(), revision: 1)
        try? await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(seeks, [20])
    }
}
