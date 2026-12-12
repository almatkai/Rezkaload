import XCTest
@testable import RezkaloadCore

final class WatchRoomTests: XCTestCase {
    private final class Harness {
        var time = 1_000_000.0
        var messages: [UUID: [[String: Any]]] = [:]
        var closes: [(UUID, UInt16)] = []
        var reasons: [String] = []
        var room: WatchRoom!
        let host = UUID(), guest = UUID()
        var welcome: [String: Any] = [:], joined: [String: Any] = [:]
        init(configuration: WatchRoom.Configuration? = nil, maxPeers: Int? = nil) {
            var config = configuration ?? WatchRoom.Configuration()
            if configuration == nil { config.burst = 10000 }
            if let maxPeers { config.maxPeers = maxPeers }
            room = WatchRoom(now: { [unowned self] in self.time }, configuration: config)
            room.send = { [unowned self] id, value in self.messages[id, default: []].append(value) }
            room.closeSocket = { [unowned self] id, code in self.closes.append((id, code)) }
            room.didClose = { [unowned self] reason in self.reasons.append(reason) }
        }
        func send(_ id: UUID, _ type: String, _ fields: [String: Any] = [:]) {
            var value = fields; value["v"] = 1; value["type"] = type
            room.receive(id, data: try! JSONSerialization.data(withJSONObject: value))
        }
        func pair() {
            room.connected(host); send(host, "create", ["name": "Host"])
            welcome = messages[host]!.first { $0["type"] as? String == "welcome" }!
            room.connected(guest); send(guest, "join", ["name": "Guest", "code": room.code!.lowercased()])
            joined = messages[guest]!.first { $0["type"] as? String == "welcome" }!
        }
        func prepare(local: Bool = false) {
            pair(); send(host, "media", ["descriptor": local ? WatchRoomTests.local : WatchRoomTests.catalog]); ready(host); ready(guest)
        }
        func ready(_ id: UUID, ready: Bool = true, buffering: Bool = false, duration: Double? = 120, epoch: Int? = nil, barrier: Int? = nil) {
            var fields: [String: Any] = ["epoch": epoch ?? room.epoch, "barrier": barrier ?? room.barrier, "ready": ready, "buffering": buffering]
            if let duration { fields["duration"] = duration }; send(id, "ready", fields)
        }
        func control(_ id: UUID, _ action: String, _ value: Double? = nil, revision: Int? = nil, epoch: Int? = nil) {
            var fields: [String: Any] = ["epoch": epoch ?? room.epoch, "revision": revision ?? room.state.revision, "action": action]
            if let value { fields[action == "seek" ? "position" : "rate"] = value }; send(id, "control", fields)
        }
        func error(_ id: UUID) -> String? { messages[id]?.last { $0["type"] as? String == "error" }?["code"] as? String }
        func resume(_ id: UUID, _ welcome: [String: Any], token: String? = nil) {
            room.connected(id); send(id, "resume", ["code": welcome["code"]!, "participantId": welcome["participantId"]!, "resumeToken": token ?? welcome["resumeToken"]!])
        }
        var peers: [[String: Any]] { room.snapshot()["peers"] as! [[String: Any]] }
    }
    private static let catalog: [String: Any] = ["kind": "catalog", "pageURL": "https://example.test/movie", "title": "Movie", "folderTitles": [], "qualityHeight": 1080]
    private static let local: [String: Any] = ["kind": "local", "title": "Local", "duration": 120.0, "fingerprint": String(repeating: "a", count: 64)]

    func testLastViewerClosingTheVideoRemovesItFromTheRoom() {
        for hostFirst in [true, false] {
            let h = Harness(); h.prepare(); h.control(h.host, "play")
            let first = hostFirst ? h.host : h.guest, last = hostFirst ? h.guest : h.host
            let epoch = h.room.epoch
            XCTAssertTrue(h.peers.allSatisfy { $0["viewing"] as? Bool == true })
            h.send(first, "viewing", ["epoch": epoch, "viewing": false])
            XCTAssertNotNil(h.room.media, "the one still watching keeps the film")
            XCTAssertFalse(h.room.state.paused, "and is not paused")
            h.send(last, "viewing", ["epoch": epoch, "viewing": false])
            XCTAssertNil(h.room.media); XCTAssertNil(h.room.mediaBy)
            XCTAssertEqual(h.room.epoch, epoch + 1); XCTAssertTrue(h.room.state.paused); XCTAssertEqual(h.room.state.position, 0)
            XCTAssertTrue(h.peers.allSatisfy { $0["viewing"] as? Bool == false && $0["ready"] as? Bool == false })
            for id in [h.host, h.guest] { XCTAssertTrue(h.messages[id]?.last?["media"] is NSNull) }
        }
    }
    func testViewingIsAnnouncedAndOnlyTheSenderStartsWithTheVideoOpen() {
        let h = Harness(); h.pair(); h.send(h.host, "media", ["descriptor": Self.catalog])
        XCTAssertEqual(h.peers.map { $0["viewing"] as? Bool }, [true, false])
        // The offer is on screen, the film is not: nothing changes and nothing is broadcast.
        let count = h.messages[h.host]!.count
        h.send(h.guest, "viewing", ["epoch": h.room.epoch, "viewing": false])
        XCTAssertEqual(h.messages[h.host]!.count, count); XCTAssertNotNil(h.room.media)
        h.send(h.guest, "viewing", ["epoch": h.room.epoch, "viewing": true])
        XCTAssertEqual(h.peers.map { $0["viewing"] as? Bool }, [true, true])
        // A message about an earlier film cannot remove this one; malformed ones are rejected.
        for id in [h.host, h.guest] { h.send(id, "viewing", ["epoch": h.room.epoch - 1, "viewing": false]) }
        XCTAssertNotNil(h.room.media)
        h.send(h.guest, "viewing", ["epoch": h.room.epoch, "viewing": 1]); XCTAssertEqual(h.error(h.guest), "bad_message")
        // The guest closes before loading: it no longer holds the host back.
        h.send(h.guest, "viewing", ["epoch": h.room.epoch, "viewing": false]); h.ready(h.host); h.control(h.host, "play")
        XCTAssertFalse(h.room.state.paused)
    }
    func testVideoNobodyHasOpenLeavesWithItsSenderOrAnExpiredReservation() {
        let left = Harness(); left.pair(); left.send(left.guest, "media", ["descriptor": Self.catalog]); left.send(left.guest, "leave")
        XCTAssertNil(left.room.media)
        let dropped = Harness(); dropped.prepare(); dropped.room.disconnected(dropped.guest)
        dropped.send(dropped.host, "viewing", ["epoch": dropped.room.epoch, "viewing": false])
        XCTAssertNotNil(dropped.room.media, "a dropped viewer may come back")
        dropped.time += 60_001; dropped.room.tick()
        XCTAssertNil(dropped.room.media)
    }
    func testViewingReportSendsEachChangeOnceAndNothingToOlderHosts() {
        var report = WatchViewingReport()
        XCTAssertNil(report.next(viewing: false, known: nil), "an older host would reject the message")
        XCTAssertNil(report.next(viewing: true, known: true))
        XCTAssertEqual(report.next(viewing: false, known: true), false)
        XCTAssertNil(report.next(viewing: false, known: true), "not repeated until acknowledged")
        XCTAssertEqual(report.next(viewing: true, known: true), true, "reopened before the acknowledgement")
        XCTAssertNil(report.next(viewing: true, known: false), "a stale snapshot does not repeat it")
        report.reset(); XCTAssertEqual(report.next(viewing: true, known: false), true, "a new film or connection starts over")
    }
    func testMeasuredRTTControlsPlayContinueAndRateWithMinimumOfLastFour() {
        let h = Harness(); h.prepare()
        h.room.measuredRTT(h.host, milliseconds: 2)
        h.control(h.host, "play")
        XCTAssertEqual(h.room.state.at, h.time + 400, "unknown guest retains conservative delay")
        h.room.measuredRTT(h.guest, milliseconds: 180)
        h.control(h.host, "pause"); h.control(h.host, "play")
        XCTAssertEqual(h.room.state.at, h.time + 330)
        h.control(h.host, "rate", 1.25)
        XCTAssertEqual(h.room.state.at, h.time + 330)
        h.room.measuredRTT(h.guest, milliseconds: 20)
        for _ in 0..<3 { h.room.measuredRTT(h.guest, milliseconds: 190) }
        h.control(h.host, "rate", 1)
        XCTAssertEqual(h.room.state.at, h.time + 250, "minimum of four retains fast sample")
        h.room.measuredRTT(h.guest, milliseconds: 190)
        h.control(h.host, "rate", 1.25)
        XCTAssertEqual(h.room.state.at, h.time + 340, "fifth sample expires the previous minimum")
        h.control(h.host, "pause"); h.control(h.host, "seek", 10)
        h.control(h.host, "play")
        XCTAssertTrue(h.room.state.paused)
        h.ready(h.host); h.ready(h.guest)
        XCTAssertFalse(h.room.state.paused)
        XCTAssertEqual(h.room.state.at, h.time + 340, "continueIfReady uses the measured delay too")
        h.control(h.host, "pause"); h.control(h.host, "rate", 1)
        XCTAssertEqual(h.room.state.at, h.time, "paused rate never schedules a delayed start")
    }
    func testRTTWaitSetExcludesCatchingUpAndDisconnectedAndResumePingsAgain() {
        let h = Harness(); var pings: [UUID] = []
        h.room.requestPing = { pings.append($0) }
        h.prepare()
        XCTAssertEqual(pings, [h.host, h.guest])
        h.room.measuredRTT(h.host, milliseconds: 2)
        h.room.measuredRTT(h.guest, milliseconds: 300)
        h.ready(h.guest, ready: false)
        h.control(h.host, "play")
        XCTAssertEqual(h.room.state.at, h.time + 250, "catching-up peer does not determine the delay")
        h.room.disconnected(h.guest)
        h.control(h.host, "pause"); h.control(h.host, "play")
        XCTAssertEqual(h.room.state.at, h.time + 250)
        let resumed = UUID(); h.resume(resumed, h.joined)
        XCTAssertEqual(pings.last, resumed)
        h.ready(resumed)
        h.control(h.host, "pause"); h.control(h.host, "play")
        XCTAssertEqual(h.room.state.at, h.time + 400, "resumed connection needs its own sample")
        h.room.measuredRTT(resumed, milliseconds: 50)
        h.control(h.host, "pause"); h.control(h.host, "play")
        XCTAssertEqual(h.room.state.at, h.time + 250)
    }

    func testMediaSenderPersistsAfterGuestLeaveAndInWelcome() throws {
        let h = Harness(); h.pair()
        XCTAssertTrue(h.welcome["mediaBy"] is NSNull)
        var descriptor = Self.catalog
        descriptor["stream"] = ["url": "https://cdn.test/video.m3u8?token=temporary"]
        h.send(h.guest, "media", ["descriptor": descriptor, "position": 17.5])
        let sender = try XCTUnwrap(h.joined["participantId"] as? String)
        XCTAssertEqual(h.room.mediaBy, sender); XCTAssertEqual(h.room.state.position, 17.5)
        XCTAssertNotNil(h.room.media?["stream"])
        h.ready(h.host)  // the host keeps watching, so the film outlives its sender
        h.send(h.guest, "leave")
        XCTAssertEqual(h.room.snapshot()["mediaBy"] as? String, sender)
        let next = UUID(); h.room.connected(next)
        h.send(next, "join", ["code": h.room.code!, "name": "Next"])
        let welcome = try XCTUnwrap(h.messages[next]?.first { $0["type"] as? String == "welcome" })
        XCTAssertEqual(welcome["mediaBy"] as? String, sender)
        h.send(h.host, "media", ["descriptor": NSNull()])
        XCTAssertEqual(h.room.mediaBy, h.welcome["participantId"] as? String)
        XCTAssertTrue(h.room.snapshot()["media"] is NSNull)
    }

    func testGuestMediaNullClearsTimelineAndReadiness() {
        let h = Harness(); h.prepare(); h.control(h.host, "seek", 40)
        let epoch = h.room.epoch, barrier = h.room.barrier
        h.send(h.guest, "media", ["descriptor": NSNull()])
        XCTAssertNil(h.error(h.guest))
        XCTAssertEqual(h.room.snapshot()["mediaBy"] as? String, h.joined["participantId"] as? String)
        XCTAssertNil(h.room.media); XCTAssertEqual(h.room.epoch, epoch + 1)
        XCTAssertEqual(h.room.barrier, barrier + 1); XCTAssertTrue(h.room.state.paused)
        XCTAssertEqual(h.room.state.position, 0); XCTAssertEqual(h.room.state.reason, "media")
        XCTAssertTrue(h.peers.allSatisfy { $0["ready"] as? Bool == false })
    }
    func testJoinReplacesDisconnectedGuestAndRevokesOldReservation() {
        let h = Harness(maxPeers: 2); h.pair(); h.room.disconnected(h.guest)
        let replacement = UUID(); h.room.connected(replacement)
        h.send(replacement, "join", ["code": h.room.code!, "name": "Replacement"])
        XCTAssertEqual(h.peers.count, 2)
        XCTAssertTrue(h.peers.contains { $0["name"] as? String == "Replacement" })
        let old = UUID(); h.resume(old, h.joined)
        XCTAssertEqual(h.error(old), "forbidden")
        let extra = UUID(); h.room.connected(extra)
        h.send(extra, "join", ["code": h.room.code!, "name": "Third"])
        XCTAssertEqual(h.error(extra), "full")
    }
    func testCrossedPauseAndUnseenPlayContinueTheRunningTimeline() throws {
        let h = Harness(); h.prepare()
        h.control(h.host, "play"); let playing = h.room.state.revision
        h.time += 10_400                                    // 10 s into playback
        h.control(h.host, "pause"); XCTAssertTrue(h.room.state.paused)
        XCTAssertEqual(h.room.state.position, 10, accuracy: 0.001)
        h.time += 300
        h.control(h.guest, "play", revision: playing)      // sent before the guest saw the pause
        XCTAssertFalse(h.room.state.paused); XCTAssertEqual(h.room.state.at, h.time)
        XCTAssertEqual(h.room.state.position, 10.3, accuracy: 0.001, "as if the pause never happened")
        let snapshot = try XCTUnwrap(h.messages[h.guest]?.last { $0["type"] as? String == "snapshot" })
        let ack = try XCTUnwrap(snapshot["lastControl"] as? [String: Any])
        XCTAssertEqual(ack["by"] as? String, h.joined["participantId"] as? String)
        XCTAssertEqual(ack["action"] as? String, "play"); XCTAssertEqual(ack["revision"] as? Int, playing)
        // A play that had seen the pause is an ordinary scheduled start from the paused spot.
        h.time += 1000; h.control(h.host, "pause"); let paused = h.room.state.position
        h.control(h.guest, "play"); XCTAssertEqual(h.room.state.position, paused); XCTAssertEqual(h.room.state.at, h.time + 400)
    }
    func testOwnPauseIsNotUndoneAndOldUndoExpires() {
        let h = Harness(); h.prepare()
        h.control(h.host, "play"); let playing = h.room.state.revision
        h.time += 5000; h.control(h.host, "pause"); let paused = h.room.state.position
        h.control(h.host, "play", revision: playing)
        XCTAssertEqual(h.room.state.position, paused); XCTAssertEqual(h.room.state.at, h.time + 400)
        h.time += 1000; h.control(h.guest, "pause"); let again = h.room.state.position
        h.time += 4000; h.control(h.host, "play", revision: playing)
        XCTAssertEqual(h.room.state.position, again, "a pause older than the undo window stays")
    }
    func testMediaStartsAtSharedPosition() {
        let h = Harness(); h.pair()
        h.send(h.host, "media", ["descriptor": Self.catalog, "position": 3327.5])
        XCTAssertNil(h.error(h.host)); XCTAssertEqual(h.room.state.position, 3327.5); XCTAssertTrue(h.room.state.paused)
        h.send(h.host, "media", ["descriptor": Self.local, "position": 1e5]); XCTAssertEqual(h.room.state.position, 120)
        h.send(h.host, "media", ["descriptor": Self.catalog, "position": -1]); XCTAssertEqual(h.error(h.host), "bad_message")
    }
    func testThreeViewersAllReadyAndOneLeavingLetsTheOthersContinue() {
        let h = Harness(); h.pair()
        let third = UUID(); h.room.connected(third); h.send(third, "join", ["name": "Third", "code": h.room.code!])
        XCTAssertEqual(h.peers.count, 3)
        h.send(h.host, "media", ["descriptor": Self.catalog]); h.ready(h.host); h.ready(h.guest)
        h.control(h.host, "play"); XCTAssertEqual(h.room.state.reason, "waiting")
        h.ready(third, duration: 125); XCTAssertEqual(h.error(third), "mismatch"); XCTAssertTrue(h.room.state.paused)
        h.ready(third, duration: 120.5); XCTAssertFalse(h.room.state.paused)
        h.time += 2000; let revision = h.room.state.revision; h.room.disconnected(third)
        XCTAssertFalse(h.room.state.paused, "the others keep watching"); XCTAssertEqual(h.room.state.revision, revision)
        // The same person coming back replaces their own reservation and catches up without stopping anyone.
        let back = UUID(); h.room.connected(back); h.send(back, "join", ["name": "Third", "code": h.room.code!])
        XCTAssertEqual(h.peers.count, 3); XCTAssertFalse(h.room.state.paused); XCTAssertEqual(h.room.state.revision, revision)
        XCTAssertEqual(h.peers.last?["catchingUp"] as? Bool, true)
    }
    func testPersistentHostIsReservedBeforeAdmission() {
        var config = WatchRoom.Configuration(); config.persistentCode = "0123456789AB"
        let h = Harness(configuration: config)
        let auth = h.room.reservePersistentHost(name: "Host")!
        let attacker = UUID(); h.room.connected(attacker); h.send(attacker, "create", ["name": "Other"])
        XCTAssertEqual(h.error(attacker), "capacity")
        h.room.connected(h.host); h.send(h.host, "resume", ["code": auth["code"]!, "participantId": auth["participantId"]!, "resumeToken": auth["resumeToken"]!])
        XCTAssertEqual(h.messages[h.host]?.first?["isHost"] as? Bool, true)
        h.room.disconnected(h.host); h.time += 100_000_000; h.room.tick()
        XCTAssertNotNil(h.room.code)
    }

    func testPersistentRoomIgnoresMaximumAge() {
        var config = WatchRoom.Configuration(); config.persistentCode = "0123456789AB"; config.maxAgeMS = 1
        let h = Harness(configuration: config); h.pair()
        h.time += 100_000_000; h.room.tick()
        XCTAssertEqual(h.room.code, config.persistentCode); XCTAssertTrue(h.reasons.isEmpty)
    }

    func testCreateJoinPrivateTokensAndSingleRoomCapacity() throws {
        let h = Harness(maxPeers: 2); h.pair()
        XCTAssertEqual(h.room.barrier, 2); XCTAssertTrue(h.room.state.paused); XCTAssertNil(h.room.media)
        XCTAssertEqual((h.joined["peers"] as? [Any])?.count, 2)
        let token = try XCTUnwrap(h.welcome["resumeToken"] as? String)
        XCTAssertEqual(token.count, 43); XCTAssertNotEqual(token, h.joined["resumeToken"] as? String)
        let snapshots = h.messages[h.guest]!.filter { $0["type"] as? String == "snapshot" }
        XCTAssertFalse(String(data: try JSONSerialization.data(withJSONObject: snapshots), encoding: .utf8)!.contains(token))
        let extra = UUID(); h.room.connected(extra); h.send(extra, "create", ["name": "Other"])
        XCTAssertEqual(h.error(extra), "capacity")
        h.send(extra, "join", ["code": h.room.code!, "name": "Third"]); XCTAssertEqual(h.error(extra), "full")
        h.send(extra, "join", ["code": "0000-0000-0000", "name": "Third"]); XCTAssertEqual(h.error(extra), "not_found")
    }
    func testGuestMediaHostOnlyCloseAndEpochReset() {
        let h = Harness(); h.prepare(); h.control(h.host, "rate", 1.5)
        h.send(h.guest, "media", ["descriptor": Self.local]); XCTAssertNil(h.error(h.guest))
        XCTAssertEqual(h.room.snapshot()["mediaBy"] as? String, h.joined["participantId"] as? String)
        h.send(h.guest, "close"); XCTAssertEqual(h.error(h.guest), "forbidden")
        let epoch = h.room.epoch, barrier = h.room.barrier, revision = h.room.state.revision
        h.send(h.host, "media", ["descriptor": Self.local])
        XCTAssertEqual(h.room.epoch, epoch + 1); XCTAssertEqual(h.room.barrier, barrier + 1)
        XCTAssertGreaterThan(h.room.state.revision, revision); XCTAssertEqual(h.room.state.position, 0); XCTAssertEqual(h.room.state.rate, 1)
        XCTAssertTrue(h.peers.allSatisfy { $0["ready"] as? Bool == false && $0["duration"] == nil })
        h.send(h.host, "close"); XCTAssertEqual(h.reasons, ["host_closed"]); XCTAssertNil(h.room.code)
    }
    func testPlayRateImmediatePauseAndPausedSeek() {
        let h = Harness(); h.prepare(); h.control(h.guest, "play")
        XCTAssertFalse(h.room.state.paused); XCTAssertEqual(h.room.state.at, h.time + 400)
        h.time += 1400; h.control(h.host, "rate", 1.5)
        XCTAssertEqual(h.room.state.position, 1); XCTAssertEqual(h.room.state.at, h.time + 400)
        h.time += 1400; h.control(h.guest, "pause")
        XCTAssertTrue(h.room.state.paused); XCTAssertEqual(h.room.state.position, 2.5); XCTAssertEqual(h.room.state.at, h.time)
        h.control(h.guest, "seek", 52.5); h.ready(h.host); h.ready(h.guest)
        XCTAssertTrue(h.room.state.paused); XCTAssertEqual(h.room.state.position, 52.5)
        h.control(h.host, "play"); XCTAssertFalse(h.room.state.paused); XCTAssertEqual(h.room.state.position, 52.5)
    }
    func testPlayingSeekNeedsLatestBarrierFromBoth() {
        let h = Harness(); h.prepare(); h.control(h.host, "play"); h.control(h.guest, "seek", 30)
        let old = h.room.barrier; h.ready(h.host); h.control(h.host, "seek", 70)
        XCTAssertTrue(h.room.state.paused); XCTAssertEqual(h.room.state.position, 70)
        h.ready(h.guest, barrier: old); XCTAssertEqual(h.error(h.guest), "stale")
        h.ready(h.guest); XCTAssertTrue(h.room.state.paused); h.ready(h.host)
        XCTAssertFalse(h.room.state.paused); XCTAssertEqual(h.room.state.position, 70); XCTAssertEqual(h.room.state.at, h.time + 400)
    }
    func testOldRevisionControlsAreLastWriterWinsAndOldEpochIsRejected() {
        let h = Harness(); h.prepare(); let revision = h.room.state.revision
        h.control(h.host, "play"); h.control(h.guest, "seek", 4, revision: revision)
        XCTAssertNil(h.error(h.guest)); XCTAssertEqual(h.room.state.position, 4)
        h.control(h.guest, "rate", 1.25, revision: revision)
        XCTAssertEqual(h.room.state.rate, 1.25); XCTAssertNil(h.error(h.guest))
        h.control(h.guest, "pause", revision: 0); XCTAssertTrue(h.room.state.paused)
        h.ready(h.host); h.ready(h.guest); h.control(h.guest, "play", revision: revision)
        XCTAssertFalse(h.room.state.paused); XCTAssertNil(h.error(h.guest))
        let epoch = h.room.epoch; h.send(h.host, "media", ["descriptor": Self.local])
        let current = h.room.state.revision
        for action in ["pause", "play", "seek", "rate"] {
            h.control(h.guest, action, ["seek", "rate"].contains(action) ? 1 : nil, revision: 0, epoch: epoch)
            XCTAssertEqual(h.error(h.guest), "stale"); XCTAssertEqual(h.room.state.revision, current)
        }
    }
    func testBothParticipantsCanPlayPauseAndSeekWithOldRevisions() {
        let h = Harness(); h.prepare()
        for id in [h.host, h.guest] {
            h.control(id, "play", revision: 0); XCTAssertFalse(h.room.state.paused)
            h.control(id, "pause", revision: 0); XCTAssertEqual(h.room.state.reason, "pause")
            h.control(id, "seek", 42, revision: 0); XCTAssertEqual(h.room.state.position, 42)
            h.ready(h.host); h.ready(h.guest); XCTAssertTrue(h.room.state.paused)
            XCTAssertNil(h.error(id))
        }
    }
    func testPlayWhileBufferingWaitsWithoutErrorAndStartsWhenBothReady() {
        let h = Harness(); h.prepare(); h.ready(h.guest, ready: false, buffering: true)
        h.control(h.host, "play")
        XCTAssertNil(h.error(h.host)); XCTAssertTrue(h.room.state.paused); XCTAssertEqual(h.room.state.reason, "waiting")
        let revision = h.room.state.revision, count = h.messages[h.host]!.count
        h.control(h.guest, "play", revision: 0)
        // No new revision, only the acknowledgement broadcast.
        XCTAssertEqual(h.room.state.revision, revision); XCTAssertEqual(h.messages[h.host]!.count, count + 1)
        XCTAssertEqual(h.room.lastControl?.action, "play")
        h.ready(h.host); XCTAssertTrue(h.room.state.paused)
        h.ready(h.guest); XCTAssertFalse(h.room.state.paused); XCTAssertEqual(h.room.state.at, h.time + 400)
    }
    func testPauseWhileWaitingPreventsAutoStartAndAlwaysBroadcasts() {
        let h = Harness(); h.prepare(); h.ready(h.guest, ready: false, buffering: true)
        h.control(h.host, "play"); h.control(h.guest, "pause", revision: 0)
        XCTAssertEqual(h.room.state.reason, "pause"); XCTAssertTrue(h.room.state.paused)
        let revision = h.room.state.revision, count = h.messages[h.host]!.count
        h.control(h.host, "pause", revision: 0)
        XCTAssertEqual(h.room.state.revision, revision); XCTAssertEqual(h.messages[h.host]!.count, count + 1)
        h.ready(h.host); h.ready(h.guest)
        XCTAssertTrue(h.room.state.paused); XCTAssertEqual(h.room.state.reason, "pause")
    }
    func testBufferingBarrierAndRecovery() {
        let h = Harness(); h.prepare(); h.control(h.host, "play"); h.time += 1000
        let before = h.room.barrier; h.ready(h.guest, ready: false, buffering: true)
        XCTAssertTrue(h.room.state.paused); XCTAssertEqual(h.room.state.reason, "buffering"); XCTAssertEqual(h.room.barrier, before + 1)
        let position = h.room.state.position
        h.ready(h.guest, ready: false, buffering: true); XCTAssertEqual(h.room.barrier, before + 1)
        h.ready(h.host, barrier: before); XCTAssertEqual(h.error(h.host), "stale")
        h.ready(h.host); XCTAssertTrue(h.room.state.paused); h.ready(h.guest)
        XCTAssertFalse(h.room.state.paused); XCTAssertEqual(h.room.state.position, position)
    }
    func testExplicitPauseCancelsPendingSeekAndBufferingIntent() {
        for seek in [false, true] {
            let h = Harness(); h.prepare(); h.control(h.host, "play")
            if seek { h.control(h.guest, "seek", 5) } else { h.ready(h.guest, ready: false, buffering: true) }
            h.control(h.host, "pause"); h.ready(h.host); h.ready(h.guest); XCTAssertTrue(h.room.state.paused)
        }
    }
    func testPlayNeedsMediaAndWaitsForBothConnected() {
        let h = Harness(); h.pair(); h.control(h.host, "play"); XCTAssertEqual(h.error(h.host), "not_ready")
        h.messages[h.host] = []
        h.send(h.host, "media", ["descriptor": Self.catalog]); h.ready(h.host); h.control(h.host, "play")
        XCTAssertNil(h.error(h.host)); XCTAssertEqual(h.room.state.reason, "waiting")
        // A viewer who left is not waited for: the one still here can watch.
        h.room.disconnected(h.guest); h.ready(h.host); h.control(h.host, "play")
        XCTAssertNil(h.error(h.host)); XCTAssertFalse(h.room.state.paused)
    }
    func testCatalogMismatchPersistsOnOmissionAndBoundsSeek() {
        let h = Harness(); h.pair(); h.send(h.host, "media", ["descriptor": Self.catalog]); h.ready(h.host)
        h.ready(h.guest, duration: 123); XCTAssertEqual(h.error(h.guest), "mismatch")
        h.ready(h.guest, duration: nil); XCTAssertEqual(h.error(h.guest), "mismatch")
        XCTAssertFalse(h.peers[1]["ready"] as! Bool); h.control(h.host, "play")
        XCTAssertNil(h.error(h.host)); XCTAssertTrue(h.room.state.paused); XCTAssertEqual(h.room.state.reason, "waiting")
        h.ready(h.guest, duration: 121.5); h.control(h.guest, "seek", 120.01); XCTAssertEqual(h.error(h.guest), "bad_message")
        h.control(h.guest, "seek", 120); XCTAssertEqual(h.room.state.position, 120)
    }
    func testLocalReadinessRequiresDurationWithinHalfSecond() {
        let h = Harness(); h.pair(); h.send(h.host, "media", ["descriptor": Self.local])
        h.ready(h.host, duration: nil); XCTAssertEqual(h.error(h.host), "mismatch")
        h.ready(h.host, duration: 120.5); h.ready(h.guest, duration: 119.49); XCTAssertEqual(h.error(h.guest), "mismatch")
        h.ready(h.guest, duration: 119.5); h.control(h.host, "play"); XCTAssertFalse(h.room.state.paused)
    }
    func testLeavingAndRejoiningNeverStopTheOthers() {
        let h = Harness(); h.prepare(); h.control(h.host, "play")
        let barrier = h.room.barrier, revision = h.room.state.revision
        h.time += 5000; h.room.disconnected(h.guest)
        XCTAssertFalse(h.room.state.paused); XCTAssertEqual(h.room.state.revision, revision); XCTAssertEqual(h.room.barrier, barrier)
        XCTAssertFalse(h.peers[1]["connected"] as! Bool)
        let resumed = UUID(); h.resume(resumed, h.joined)
        XCTAssertFalse(h.room.state.paused, "the rejoining viewer catches up to the running room")
        XCTAssertEqual(h.room.state.revision, revision); XCTAssertEqual(h.peers[1]["catchingUp"] as? Bool, true)
        h.ready(resumed, ready: false, buffering: true)
        XCTAssertFalse(h.room.state.paused, "a catching-up viewer's loading never stalls the room")
        h.ready(resumed); XCTAssertEqual(h.peers[1]["catchingUp"] as? Bool, false); XCTAssertFalse(h.room.state.paused)
        // Closing the player (ready → not ready) is a dropout, not a stall: the others continue.
        h.ready(resumed, ready: false); XCTAssertFalse(h.room.state.paused); XCTAssertEqual(h.peers[1]["catchingUp"] as? Bool, true)
        // A dropped-out viewer does not block a later start either.
        h.control(h.host, "pause"); h.control(h.host, "play"); XCTAssertFalse(h.room.state.paused)
        // A real stall of a viewer the room waits for still pauses everyone.
        h.ready(h.host, ready: false, buffering: true); XCTAssertTrue(h.room.state.paused); XCTAssertEqual(h.room.state.reason, "buffering")
    }
    func testHostRightsNeverTransferAndTokensAreChecked() {
        let h = Harness(); h.pair(); h.room.disconnected(h.host)
        h.send(h.guest, "media", ["descriptor": Self.catalog]); XCTAssertNil(h.error(h.guest))
        h.send(h.guest, "close"); XCTAssertEqual(h.error(h.guest), "forbidden")
        let bad = UUID(); h.resume(bad, h.welcome, token: String(repeating: "A", count: 43)); XCTAssertEqual(h.error(bad), "forbidden")
        let foreign = UUID(); h.resume(foreign, h.welcome, token: h.joined["resumeToken"] as? String); XCTAssertEqual(h.error(foreign), "forbidden")
        let good = UUID(); h.resume(good, h.welcome)
        XCTAssertTrue(h.messages[good]!.first!["isHost"] as! Bool)
        let duplicate = UUID(); h.resume(duplicate, h.welcome); XCTAssertEqual(h.error(duplicate), "forbidden")
    }
    func testGuestLeaveInvalidatesTokenAndFreesSlot() {
        let h = Harness(); h.pair(); h.send(h.guest, "leave"); XCTAssertEqual(h.peers.count, 1)
        let next = UUID(); h.resume(next, h.joined); XCTAssertEqual(h.error(next), "forbidden")
        h.send(next, "join", ["name": "Next", "code": h.room.code!]); XCTAssertEqual(h.peers.count, 2)
        XCTAssertNotEqual(h.peers[1]["id"] as? String, h.joined["participantId"] as? String)
    }
    func testReservationsExpireAt60SecondsAndHostTimeoutCloses() {
        let h = Harness(); h.pair(); h.room.disconnected(h.guest)
        h.time += 59999; h.room.tick(); XCTAssertEqual(h.peers.count, 2)
        h.time += 1; h.room.tick(); XCTAssertEqual(h.peers.count, 1)
        h.room.disconnected(h.host); h.time += 60000; h.room.tick(); XCTAssertNil(h.room.code); XCTAssertEqual(h.reasons, ["host_timeout"])
    }
    func testTTLAndShutdown() {
        let h = Harness(); h.pair(); h.time += 43_200_000; h.room.tick(); XCTAssertEqual(h.reasons, ["expired"])
        let s = Harness(); s.pair(); s.room.shutdown(); s.room.shutdown()
        XCTAssertEqual(s.reasons, ["shutdown"]); XCTAssertNil(s.room.code)
    }
    func testAuthDeadlineUnaffectedByPingAndPeriodicSnapshotsDoNotRevise() {
        let h = Harness(); let id = UUID(); h.room.connected(id); h.send(id, "ping", ["t0": 42.25])
        XCTAssertEqual(h.messages[id]!.last!["serverTime"] as? Double, h.time)
        h.time += 10000; h.room.tick(); XCTAssertTrue(h.closes.contains { $0 == (id, 1008) })
        h.prepare(); let revision = h.room.state.revision
        let count = h.messages[h.host]!.count; h.time += 5000; h.room.tick()
        XCTAssertEqual(h.messages[h.host]!.count, count + 1); XCTAssertEqual(h.room.state.revision, revision)
        h.control(h.host, "play"); let playing = h.room.state
        h.time += 1000; h.room.tick(); XCTAssertEqual(h.room.state, playing)
    }
    func testStrictJSONValidationUnknownFieldsAndPayloadBoundary() throws {
        let h = Harness(); let id = UUID(); h.room.connected(id)
        for raw in ["{", "null", "[]", "{\"v\":true,\"type\":\"ping\",\"t0\":0}", "{\"v\":1,\"type\":\"ping\",\"t0\":false}", "{\"v\":2,\"type\":\"ping\",\"t0\":0}", "{\"v\":1,\"type\":\"ping\",\"t0\":0,\"secret\":1}"] {
            h.room.receive(id, data: Data(raw.utf8)); XCTAssertEqual(h.error(id), "bad_message", raw)
        }
        h.room.receive(id, data: Data("{}".utf8), binary: true); XCTAssertEqual(h.error(id), "bad_message")
        let invalid = Data("{}".utf8) + Data(repeating: 32, count: 16382)
        h.room.receive(id, data: invalid); XCTAssertEqual(h.closes.count, 0)
        h.room.receive(id, data: invalid + Data([32])); XCTAssertTrue(h.closes.contains { $0 == (id, 1009) })
        h.prepare()
        for fields: [String: Any] in [["action": "rate", "rate": 0.49], ["action": "seek", "position": -1], ["action": "play", "position": 20], ["action": "play", "rate": 1]] {
            var fields = fields; fields["epoch"] = h.room.epoch; fields["revision"] = h.room.state.revision
            h.send(h.guest, "control", fields); XCTAssertEqual(h.error(h.guest), "bad_message")
        }
    }
    func testMessageBucketBurst20ThenRateLimited() {
        let h = Harness(configuration: .init()); let id = UUID(); h.room.connected(id)
        for i in 0..<21 { h.send(id, "ping", ["t0": i]) }
        XCTAssertEqual(h.messages[id]!.filter { $0["type"] as? String == "pong" }.count, 20)
        XCTAssertEqual(h.error(id), "rate_limited"); XCTAssertTrue(h.closes.contains { $0 == (id, 1008) })
    }
    func testStrictDescriptorsAndOutboundBudget() throws {
        XCTAssertTrue(WatchRoom.validDescriptor(Self.catalog)); XCTAssertTrue(WatchRoom.validDescriptor(Self.local))
        for raw in ["https://u:p@example.test/movie", "https://example.test/movie?token=x", "https://example.test/%65mbed/1", "https://example.test/video.mp4/stream", "https://example.test/video.%6d3u8"] {
            var descriptor = Self.catalog; descriptor["pageURL"] = raw; XCTAssertFalse(WatchRoom.validDescriptor(descriptor), raw)
        }
        var secret = Self.local; secret["path"] = "/private/file"; XCTAssertFalse(WatchRoom.validDescriptor(secret))
        var descriptor = Self.catalog; descriptor["year"] = 2011; XCTAssertTrue(WatchRoom.validDescriptor(descriptor))
        descriptor["folderTitles"] = Array(repeating: String(repeating: "界", count: 160), count: 16)
        descriptor["title"] = String(repeating: "界", count: 300); descriptor["year"] = String(repeating: "界", count: 100)
        descriptor["voiceTitle"] = String(repeating: "界", count: 160)
        descriptor["pageURL"] = "https://example.test/" + String(repeating: "界", count: 1400)
        while try JSONSerialization.data(withJSONObject: descriptor, options: [.withoutEscapingSlashes]).count + 3 <= 14 * 1024 { descriptor["pageURL"] = (descriptor["pageURL"] as! String) + "界" }
        XCTAssertTrue(WatchRoom.validDescriptor(descriptor))
        let h = Harness(); h.room.connected(h.host); h.send(h.host, "create", ["name": String(repeating: "界", count: 80)])
        h.send(h.host, "media", ["descriptor": descriptor]); h.room.connected(h.guest)
        h.send(h.guest, "join", ["code": h.room.code!, "name": String(repeating: "界", count: 80)])
        for value in h.messages.values.flatMap({ $0 }) { XCTAssertLessThanOrEqual(try JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes]).count, 16384) }
    }
    func testSharedInviteFixturesAndTailnetBoundaries() throws {
        struct Fixtures: Decodable {
            struct Invite: Decodable { let input: String; let valid: Bool; let endpoint: String?; let code: String? }
            let invites: [Invite]
        }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixtures = try JSONDecoder().decode(Fixtures.self, from: Data(contentsOf: root.appendingPathComponent("shared/watch-fixtures.json")))
        for sample in fixtures.invites {
            if sample.valid {
                let parsed = try WatchProtocol.parseInvite(sample.input)
                XCTAssertEqual(parsed.endpoint.absoluteString, sample.endpoint); XCTAssertEqual(parsed.code, sample.code)
            } else { XCTAssertThrowsError(try WatchProtocol.parseInvite(sample.input), sample.input) }
        }
        for host in ["100.64.0.0", "100.127.255.255", "mac.tail.ts.net", "fd7a:115c:a1e0::1", "fd7a:115c:a1e0:ffff::ffff"] { XCTAssertTrue(WatchProtocol.isTailscaleHost(host), host) }
        for host in ["100.63.255.255", "100.128.0.0", "100.67.1.999", "ts.net", "x.ts.net.evil.test", "x.ts.net.", "fd7a:115c:a1e1::1", "evil..ts.net"] { XCTAssertFalse(WatchProtocol.isTailscaleHost(host), host) }
        XCTAssertEqual(try WatchProtocol.endpoint("localhost:1234").absoluteString, "ws://localhost:1234/ws")
        XCTAssertThrowsError(try WatchProtocol.roomCode("AAAA--AAAA-AAAA"))
    }
}
