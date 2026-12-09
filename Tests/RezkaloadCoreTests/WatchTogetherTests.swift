import XCTest
@testable import RezkaloadCore

final class WatchTogetherTests: XCTestCase {
    private struct Fixture: Decodable {
        struct Timeline: Decodable { let name: String; let state: WatchTimeline; let now: Double; let expectedPosition: Double; let shouldPlay: Bool }
        struct Endpoint: Decodable { let input: String; let valid: Bool; let normalized: String? }
        struct Drift: Decodable { let name: String; let target: Double; let actual: Double; let paused: Bool; let rate: Double; let correcting: Bool?; let expectedAction: String; let expectedRate: Double?; let expectedPosition: Double? }
        struct Fingerprint: Decodable { let name: String; let base64: String?; let pattern: String?; let size: Int; let expected: String }
        let version: Int
        let timeline: [Timeline]
        let endpoints: [Endpoint]
        let drift: [Drift]
        let localFingerprint: [Fingerprint]
        let catalogDescriptor: WatchMedia
        let localDescriptor: WatchMedia
    }
    private func fixtures() throws -> Fixture {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: root.appendingPathComponent("shared/watch-fixtures.json")))
    }

    func testSharedTimelineAndScheduledStart() throws {
        let fixture = try fixtures()
        XCTAssertEqual(fixture.version, 1)
        for sample in fixture.timeline {
            XCTAssertTrue(sample.state.isValid, sample.name)
            XCTAssertEqual(sample.state.position(at: sample.now), sample.expectedPosition, accuracy: 0.000001, sample.name)
            XCTAssertEqual(!sample.state.paused && sample.now >= sample.state.at, sample.shouldPlay, sample.name)
        }
    }

    func testSharedEndpointValidation() throws {
        for sample in try fixtures().endpoints {
            if sample.valid { XCTAssertEqual(try WatchProtocol.endpoint(sample.input).absoluteString, sample.normalized) }
            else { XCTAssertThrowsError(try WatchProtocol.endpoint(sample.input), sample.input) }
        }
        for input in ["wss://rooms.example/ws?", "wss://rooms.example/ws#", "ws://127.1/ws", "ws://localhost.evil.test/ws"] {
            XCTAssertThrowsError(try WatchProtocol.endpoint(input), input)
        }
    }

    func testSharedDriftCorrection() throws {
        for sample in try fixtures().drift {
            let state = WatchTimeline(revision: 1, paused: sample.paused, position: sample.target, rate: sample.rate, at: 1000, reason: "play")
            let correction = state.correction(localPosition: sample.actual, serverTime: 1000, correcting: sample.correcting ?? false)
            switch correction {
            case .none: XCTAssertEqual(sample.expectedAction, "none", sample.name)
            case .rate(let rate):
                XCTAssertEqual(sample.expectedAction, "rate", sample.name)
                XCTAssertEqual(rate, try XCTUnwrap(sample.expectedRate), accuracy: 0.000001, sample.name)
            case .seek(let position):
                XCTAssertEqual(sample.expectedAction, "seek", sample.name)
                XCTAssertEqual(position, try XCTUnwrap(sample.expectedPosition), accuracy: 0.000001, sample.name)
            }
        }
    }

    func testTightSyncThresholds() {
        let playing = WatchTimeline(revision: 1, paused: false, position: 10, rate: 1, at: 0, reason: "play")
        XCTAssertEqual(playing.correction(localPosition: 10 - 0.0199, serverTime: 0), .none, "20 ms dead-band")
        XCTAssertEqual(playing.correction(localPosition: 9.97, serverTime: 0), .rate(1.03))
        XCTAssertEqual(playing.correction(localPosition: 10.012, serverTime: 0), .none, "12 ms ahead is inside the dead-band")
        XCTAssertEqual(playing.correction(localPosition: 10.012, serverTime: 0, correcting: true), .rate(1 - 0.012), "but keeps correcting until 10 ms")
        XCTAssertEqual(playing.correction(localPosition: 9, serverTime: 0), .rate(1.06), "1 s is still a smooth correction")
        XCTAssertEqual(playing.correction(localPosition: 8.999, serverTime: 0), .seek(10))
    }

    func testWatchLogWritesScalarJSONLinesWithoutPaths() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = WatchLog(directory: directory, maxBytes: 300)
        log.write("ready", ["ready": true, "errorMs": 12.3456, "url": "https://cdn/x.m3u8", "nested": ["a": 1]])
        log.flush()
        let line = try XCTUnwrap(String(contentsOf: log.file, encoding: .utf8).split(separator: "\n").first)
        let value = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        XCTAssertEqual(value["event"] as? String, "ready")
        XCTAssertEqual(value["ready"] as? Bool, true)
        XCTAssertEqual(value["errorMs"] as? Double, 12.346)
        XCTAssertNil(value["url"]); XCTAssertNil(value["nested"])
        for _ in 0..<5 { log.write("sync", ["padding": String(repeating: "x", count: 60)]) }
        log.flush()
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("watch.1.log").path), "rotates past maxBytes")
    }

    func testSharedSampledFingerprints() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        for sample in try fixtures().localFingerprint {
            let data: Data
            if let encoded = sample.base64 { data = try XCTUnwrap(Data(base64Encoded: encoded)) }
            else {
                XCTAssertEqual(sample.pattern, "ascending-mod-251")
                data = Data((0..<sample.size).map { UInt8($0 % 251) })
            }
            XCTAssertEqual(data.count, sample.size)
            try data.write(to: file)
            XCTAssertEqual(try WatchProtocol.fingerprint(file), sample.expected, sample.name)
        }
    }

    func testSafeDescriptorsAndPrivateFieldsExcluded() throws {
        let fixture = try fixtures()
        try fixture.catalogDescriptor.validate()
        try fixture.localDescriptor.validate()
        let data = try JSONEncoder().encode(fixture.catalogDescriptor)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(object.keys), Set(["kind", "pageURL", "title", "year", "folderTitles", "voiceTitle", "qualityHeight"]))
        XCTAssertThrowsError(try WatchProtocol.pageURL(URL(string: "https://user:pass@example.com/title")!))
        XCTAssertThrowsError(try WatchProtocol.pageURL(URL(string: "https://cdn.test/video.m3u8?token=private")!))
        for raw in ["https://cdn.test/video.mp4", "https://cdn.test/video.%6d3u8", "https://site.test/embed/secret"] {
            XCTAssertThrowsError(try WatchProtocol.pageURL(URL(string: raw)!))
        }
        let localObject = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(fixture.localDescriptor)) as? [String: Any])
        XCTAssertEqual(Set(localObject.keys), Set(["kind", "title", "duration", "fingerprint"]))
        XCTAssertEqual(try WatchProtocol.pageURL(URL(string: "https://example.com/title?secret=private#fragment")!).absoluteString, "https://example.com/title")
        var invalid = fixture.catalogDescriptor
        invalid.pageURL = URL(string: "https://example.com/title?token=private")
        XCTAssertThrowsError(try invalid.validate())
        var local = fixture.localDescriptor
        local.fingerprint = String(repeating: "A", count: 64)
        XCTAssertThrowsError(try local.validate())
    }

    func testClockUsesBoundedMinimumRTTWindow() {
        var clock = WatchClock()
        XCTAssertFalse(clock.hasSample)
        clock.record(sent: 1000, received: 1020, server: 1110)
        clock.record(sent: 2000, received: 2200, server: 2300)
        XCTAssertTrue(clock.hasSample)
        XCTAssertEqual(clock.offset, 100)
        XCTAssertEqual(clock.serverTime(local: 3000), 3100)
        clock.record(sent: 5000, received: 4000, server: 9000)
        XCTAssertEqual(clock.offset, 100)
        for index in 0..<8 { clock.record(sent: Double(index * 1000), received: Double(index * 1000 + 10), server: Double(index * 1000 + 205)) }
        XCTAssertEqual(clock.offset, 200)
    }

    func testBarrierWireDecodingAndTextLimits() throws {
        let fixture = try fixtures()
        let state = try JSONSerialization.jsonObject(with: JSONEncoder().encode(fixture.timeline[0].state))
        let descriptor = try JSONSerialization.jsonObject(with: JSONEncoder().encode(fixture.localDescriptor))
        let bytes = try JSONSerialization.data(withJSONObject: ["v": 1, "type": "snapshot", "code": "0123-ABCD-EFGH",
                                                               "epoch": 2, "barrier": 7, "state": state, "media": descriptor, "peers": []])
        let snapshot = try JSONDecoder().decode(WatchMessage.self, from: bytes)
        XCTAssertEqual(snapshot.epoch, 2)
        XCTAssertEqual(snapshot.barrier, 7)
        XCTAssertEqual(snapshot.media, fixture.localDescriptor)
        XCTAssertNil(snapshot.resumeToken)
        XCTAssertFalse(WatchProtocol.validText("name\nsecret", maximum: 80))
        XCTAssertFalse(WatchProtocol.validText(String(repeating: "😀", count: 41), maximum: 80))
        XCTAssertFalse(WatchProtocol.validText("  ", maximum: 80))
    }

    func testRoomCodeNormalizationAndTimelineValidation() throws {
        XCTAssertEqual(try WatchProtocol.roomCode("0123-abcd-efgh"), "0123ABCDEFGH")
        XCTAssertThrowsError(try WatchProtocol.roomCode("0123-ABCD-EFGI"))
        XCTAssertThrowsError(try WatchProtocol.roomCode("short"))
        XCTAssertFalse(WatchTimeline(revision: -1, paused: false, position: 0, rate: 1, at: 0, reason: "play").isValid)
        XCTAssertFalse(WatchTimeline(revision: 1, paused: false, position: .nan, rate: 1, at: 0, reason: "play").isValid)
        XCTAssertFalse(WatchTimeline(revision: 1, paused: false, position: 0, rate: 3, at: 0, reason: "play").isValid)
    }
}
