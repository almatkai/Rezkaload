import XCTest
@testable import RezkaloadCore

final class WatchReadinessTests: XCTestCase {
    func testShortBufferWaitsForTenSecondsAhead() {
        var gate = WatchReadiness()
        XCTAssertFalse(gate.update(playable: true, position: 20, duration: 120, ranges: [20...23], now: 0))
        XCTAssertTrue(gate.update(playable: true, position: 20, duration: 120, ranges: [20...30], now: 250))
        XCTAssertTrue(gate.update(playable: true, position: 21, duration: 120, ranges: [20...24], now: 500), "ready stays latched until a stall/seek/barrier")
    }

    func testFallbackRequiresEightContinuousPlayableSeconds() {
        var gate = WatchReadiness()
        XCTAssertFalse(gate.update(playable: true, position: 0, duration: 120, ranges: [0...3], now: 1_000))
        XCTAssertFalse(gate.update(playable: true, position: 0, duration: 120, ranges: [0...3], now: 8_999))
        XCTAssertTrue(gate.update(playable: true, position: 0, duration: 120, ranges: [0...3], now: 9_000))
    }

    func testPlayabilityDipKeepsLatchAndResetRestartsClock() {
        var gate = WatchReadiness()
        XCTAssertTrue(gate.update(playable: true, position: 0, duration: 120, ranges: [0...20], now: 0))
        XCTAssertFalse(gate.update(playable: false, position: 0, duration: 120, ranges: [], now: 5_000))
        XCTAssertTrue(gate.update(playable: true, position: 0, duration: 120, ranges: [0...3], now: 5_500), "a likelyToKeepUp flicker must not pause the room")
        gate = WatchReadiness() // a real stall resets explicitly
        XCTAssertFalse(gate.update(playable: true, position: 0, duration: 120, ranges: [0...3], now: 5_750))
        XCTAssertFalse(gate.update(playable: false, position: 0, duration: 120, ranges: [], now: 5_900))
        XCTAssertFalse(gate.update(playable: true, position: 0, duration: 120, ranges: [0...3], now: 6_000))
        XCTAssertFalse(gate.update(playable: true, position: 0, duration: 120, ranges: [0...3], now: 13_999))
        XCTAssertTrue(gate.update(playable: true, position: 0, duration: 120, ranges: [0...3], now: 14_000))
        gate = WatchReadiness() // same reset for a new barrier or seek
        XCTAssertFalse(gate.update(playable: true, position: 0, duration: 120, ranges: [0...3], now: 20_000))
    }

    func testBufferedToEndDoesNotWaitForTenSeconds() {
        var gate = WatchReadiness()
        XCTAssertTrue(gate.update(playable: true, position: 117, duration: 120, ranges: [116...120], now: 0))
    }

    func testDisjointFutureBufferDoesNotCountAndAdjacentRangesMerge() {
        var gate = WatchReadiness()
        XCTAssertFalse(gate.update(playable: true, position: 20, duration: 120, ranges: [20...23, 30...120], now: 0))
        XCTAssertTrue(gate.update(playable: true, position: 20, duration: 120, ranges: [25...30, 20...25], now: 250))
    }
}
