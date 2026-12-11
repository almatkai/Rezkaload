import XCTest
@testable import RezkaloadCore

final class WatchSpeedTests: XCTestCase {
    private struct Fixtures: Decodable {
        struct Delays: Decodable {
            struct Case: Decodable { let name: String; let rtts: [Double?]; let expectedMs: Double }
            let cases: [Case]
        }
        struct Readiness: Decodable {
            struct Case: Decodable {
                let name: String; let position: Double; let duration: Double
                let ranges: [[Double]]; let fast: Bool; let expectedReady: Bool
            }
            let cases: [Case]
        }
        let startDelay: Delays
        let readiness: Readiness
    }
    private func fixtures() throws -> Fixtures {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try JSONDecoder().decode(Fixtures.self, from: Data(contentsOf: root.appendingPathComponent("shared/watch-fixtures.json")))
    }
    func testSharedStartDelaysAndConfiguredUpperBound() throws {
        for value in try fixtures().startDelay.cases {
            XCTAssertEqual(WatchRoom.startDelay(rtts: value.rtts), value.expectedMs, value.name)
        }
        XCTAssertEqual(WatchRoom.startDelay(rtts: [3, 8], maximum: 20), 20)
        XCTAssertEqual(WatchRoom.startDelay(rtts: [nil], maximum: 20), 20)
        XCTAssertEqual(WatchRoom.startDelay(rtts: [900], maximum: 700), 400)
    }
    func testSharedNetworkReadiness() throws {
        for value in try fixtures().readiness.cases {
            var gate = WatchReadiness()
            XCTAssertEqual(gate.update(playable: true, position: value.position, duration: value.duration,
                                       ranges: value.ranges.map { $0[0]...$0[1] }, now: 0, fast: value.fast), value.expectedReady, value.name)
        }
    }
    func testAccessLogSpeedRequiresEnoughMeasuredDuration() {
        XCTAssertTrue(WatchReadiness.fastNetwork(segmentsDuration: 6, transferDuration: 2))
        XCTAssertTrue(WatchReadiness.fastNetwork(segmentsDuration: 4, transferDuration: 1))
        XCTAssertFalse(WatchReadiness.fastNetwork(segmentsDuration: 3.9, transferDuration: 0.1))
        XCTAssertFalse(WatchReadiness.fastNetwork(segmentsDuration: 6, transferDuration: 2.01))
        XCTAssertFalse(WatchReadiness.fastNetwork(segmentsDuration: 6, transferDuration: 0))
        XCTAssertFalse(WatchReadiness.fastNetwork(segmentsDuration: -1, transferDuration: 1))
        XCTAssertFalse(WatchReadiness.fastNetwork(segmentsDuration: .infinity, transferDuration: 1))
        var gate = WatchReadiness()
        XCTAssertFalse(gate.update(playable: true, position: 0, duration: 100, ranges: [], now: 1, fast: true))
        XCTAssertFalse(gate.update(playable: true, position: 0, duration: 100, ranges: [], now: 4000, fast: true))
        XCTAssertTrue(gate.update(playable: true, position: 0, duration: 100, ranges: [], now: 4001, fast: true))
    }
    func testAcceptAutostartOnlyOnceAfterBinding() {
        var gate = WatchAcceptAutostart()
        XCTAssertFalse(gate.attached(epoch: 1, paused: true), "ordinary sharing/reopening does not autostart")
        gate.accept(epoch: 1)
        XCTAssertFalse(gate.attached(epoch: 2, paused: true), "wrong media cannot consume the acceptance")
        XCTAssertTrue(gate.attached(epoch: 1, paused: true))
        XCTAssertFalse(gate.attached(epoch: 1, paused: true))
        gate.accept(epoch: 1)
        XCTAssertFalse(gate.attached(epoch: 1, paused: true), "reopening the same epoch does not restart it")
        gate.accept(epoch: 2)
        XCTAssertFalse(gate.attached(epoch: 2, paused: false), "already playing")
        gate.accept(epoch: 2)
        XCTAssertFalse(gate.attached(epoch: 2, paused: true))
        gate.accept(epoch: 3); gate.cancel()
        XCTAssertFalse(gate.attached(epoch: 3, paused: true), "disconnect/dismiss cancels pending acceptance")
    }
    @MainActor
    func testPreparationReusesInflightAndCompletedResultAndExpires() async throws {
        var now = 0.0, calls = 0
        let cache = WatchPreparation<Int, Int>(now: { now })
        let first = cache.prepare(key: 1) { calls += 1; await Task.yield(); return 7 }
        let joined = cache.prepare(key: 1) { calls += 100; return 8 }
        let a = try await first.value, b = try await joined.value
        XCTAssertEqual(a, 7); XCTAssertEqual(b, 7); XCTAssertEqual(calls, 1)
        now = 599
        let reused = try await cache.prepare(key: 1) { calls += 1; return 9 }.value
        XCTAssertEqual(reused, 7); XCTAssertEqual(calls, 1)
        now = 600
        let renewed = try await cache.prepare(key: 1) { calls += 1; return 9 }.value
        XCTAssertEqual(renewed, 9); XCTAssertEqual(calls, 2)
    }
    @MainActor
    func testPreparationCancelsLateResultOnMediaChangeAndExplicitDismissal() async throws {
        let cache = WatchPreparation<Int, Int>()
        var continuation: CheckedContinuation<Int, Never>?
        let previous = cache.prepare(key: 1) { await withCheckedContinuation { continuation = $0 } }
        await Task.yield()
        let current = cache.prepare(key: 2) { 22 }
        let value = try await current.value
        XCTAssertEqual(value, 22)
        continuation?.resume(returning: 11)
        do { _ = try await previous.value; XCTFail("superseded result must not install") }
        catch { XCTAssertTrue(error is CancellationError) }
        cache.cancel()
        let reopened = try await cache.prepare(key: 2) { 33 }.value
        XCTAssertEqual(reopened, 33)
    }
    @MainActor
    func testFailedPreparationRetriesOnAccept() async throws {
        let cache = WatchPreparation<Int, Int>()
        enum Failed: Error { case source }
        do { _ = try await cache.prepare(key: 1) { throw Failed.source }.value; XCTFail() } catch {}
        let retried = try await cache.prepare(key: 1) { 5 }.value
        XCTAssertEqual(retried, 5)
    }
    @MainActor
    func testStoredSourceSkipsCardAndFailedProbeResolvesOnce() async throws {
        var resolves = 0, probes = 0
        let saved = try await StreamSourceOpening.choose(stored: "saved", probe: { _ in probes += 1; return true }, resolve: { resolves += 1; return "card" })
        XCTAssertEqual(saved.source, "saved"); XCTAssertTrue(saved.stored)
        XCTAssertEqual(probes, 1); XCTAssertEqual(resolves, 0)
        let expired = try await StreamSourceOpening.choose(stored: "saved", probe: { _ in probes += 1; return false }, resolve: { resolves += 1; return "card" })
        XCTAssertEqual(expired.source, "card"); XCTAssertFalse(expired.stored)
        XCTAssertEqual(probes, 2); XCTAssertEqual(resolves, 1)
        let fallback = try await StreamSourceOpening.choose(stored: Optional<String>.none, probe: { _ in XCTFail(); return true }, resolve: { resolves += 1; return "fresh" })
        XCTAssertEqual(fallback.source, "fresh"); XCTAssertFalse(fallback.stored)
        XCTAssertEqual(resolves, 2)
    }
    @MainActor
    func testStoredSourcePlaybackFailureRenewsCardOnceAndKeepsResumePosition() async throws {
        var recovery = PlaybackSourceRecovery()
        let bookmark = 123.5
        var resolves = 0
        // The saved URL passes the probe, then AVPlayerItem fails before ready.
        let stored = try await StreamSourceOpening.choose(stored: bookmark, probe: { _ in true }, resolve: { XCTFail(); return 0 })
        XCTAssertTrue(stored.stored)
        XCTAssertTrue(recovery.claim())
        let fallback = try await StreamSourceOpening.choose(stored: Optional<Double>.none, probe: { _ in XCTFail(); return true }, resolve: { resolves += 1; return bookmark })
        XCTAssertEqual(fallback.source, stored.source, "source replacement retains the same bookmark")
        XCTAssertFalse(recovery.claim(), "second source failure must become an ordinary error")
        XCTAssertEqual(resolves, 1)
    }

    func testCheckpointCoalescingKeepsNewestAndValidatesFingerprint() {
        var buffer = DownloadCheckpointBuffer()
        let id = UUID(), other = UUID()
        let saved = ResumeState(fingerprint: "a", segmentsDone: 10, bytesDone: 100)
        XCTAssertTrue(buffer.record(id, resume: saved, persisted: nil))
        XCTAssertFalse(buffer.record(id, resume: .init(fingerprint: "a", segmentsDone: 9, bytesDone: 90), persisted: nil))
        XCTAssertTrue(buffer.record(id, resume: .init(fingerprint: "a", segmentsDone: 11, bytesDone: 110), persisted: saved))
        XCTAssertTrue(buffer.record(other, resume: saved, persisted: nil))
        XCTAssertEqual(buffer.take(id)?.segmentsDone, 11, "terminal transitions flush the latest checkpoint")
        XCTAssertEqual(buffer.takeAll().count, 1)
        XCTAssertTrue(buffer.takeAll().isEmpty)
        XCTAssertTrue(buffer.record(id, resume: .init(fingerprint: "b", segmentsDone: 1, bytesDone: 10), persisted: saved))
        XCTAssertEqual(buffer.take(id)?.fingerprint, "b")
    }
    func testHistoryWriteIsDeferredAndContinuousChangesDoNotPostponeIt() {
        var schedule = HistoryWriteSchedule()
        schedule.changed(now: 0)
        for tick in 1...9 { schedule.changed(now: Double(tick) / 10) }
        XCTAssertEqual(schedule.deadline, 1)
        XCTAssertFalse(schedule.take(now: 0.999))
        XCTAssertTrue(schedule.take(now: 1))
        XCTAssertFalse(schedule.take(now: 1))
        schedule.changed(now: 1.01)
        XCTAssertFalse(schedule.take(now: 2))
        XCTAssertTrue(schedule.take(now: 1.02, force: true), "termination writes the latest state immediately")
        XCTAssertNil(schedule.deadline)
    }
    func testOpenTimingRequiresReadyAndPlayingAndEmitsOnce() {
        var timing = PlaybackOpenTiming(now: 100)
        timing.found(source: "stored", now: 200)
        XCTAssertNil(timing.firstPlayback(now: 300, ready: true, playing: false))
        timing.found(source: "fallback", now: 400)
        XCTAssertNil(timing.firstPlayback(now: 450, ready: false, playing: true))
        let log = timing.firstPlayback(now: 500, ready: true, playing: true)
        XCTAssertEqual(log?["source"] as? String, "fallback")
        XCTAssertEqual(log?["msToSource"] as? Double, 300)
        XCTAssertEqual(log?["msToFirstFrame"] as? Double, 400)
        XCTAssertNil(timing.firstPlayback(now: 600, ready: true, playing: true))
    }
}
