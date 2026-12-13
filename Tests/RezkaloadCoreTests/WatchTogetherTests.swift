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

    func testSharedStreamHintsAndStrictWireValidation() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let values = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("shared/watch-fixtures.json"))) as? [String: Any])
        for key in ["catalogStreamDescriptor", "catalogStreamMinimal"] {
            let object = try XCTUnwrap(values[key] as? [String: Any])
            XCTAssertTrue(WatchRoom.validDescriptor(object), key)
            let descriptor = try JSONDecoder().decode(WatchMedia.self, from: JSONSerialization.data(withJSONObject: object))
            try descriptor.validate()
            XCTAssertEqual(try JSONDecoder().decode(WatchMedia.self, from: descriptor.encoded()), descriptor)
        }
        let invalid = try XCTUnwrap(values["invalidStreamHints"] as? [Any]) + [NSNull(), true, 3]
        for (index, hint) in invalid.enumerated() {
            var object = try XCTUnwrap(values["catalogDescriptor"] as? [String: Any]); object["stream"] = hint
            XCTAssertFalse(WatchRoom.validDescriptor(object), "hint \(index)")
            XCTAssertThrowsError(try JSONDecoder().decode(WatchMedia.self, from: JSONSerialization.data(withJSONObject: object)).validate(), "hint \(index)")
            var local = try XCTUnwrap(values["localDescriptor"] as? [String: Any]); local["stream"] = hint
            XCTAssertFalse(WatchRoom.validDescriptor(local))
            XCTAssertThrowsError(try JSONDecoder().decode(WatchMedia.self, from: JSONSerialization.data(withJSONObject: local)).validate())
        }
        var local = try fixtures().localDescriptor
        local.stream = WatchStreamHint(url: "https://cdn.test/video.m3u8")
        XCTAssertThrowsError(try local.validate())
    }

    func testDescriptorBudgetDropsSubtitlesThenStream() throws {
        var descriptor = try fixtures().catalogDescriptor
        let longURL = "https://cdn.test/" + String(repeating: "a", count: 4000)
        descriptor.stream = WatchStreamHint(url: longURL, subtitles: (0..<8).map {
            WatchStreamHint.Subtitle(label: "S\($0)", url: longURL)
        })
        XCTAssertThrowsError(try descriptor.validate())
        let withoutSubtitles = try descriptor.fittingWireBudget()
        XCTAssertNotNil(withoutSubtitles.stream); XCTAssertNil(withoutSubtitles.stream?.subtitles)
        descriptor.folderTitles = Array(repeating: String(repeating: "界", count: 160), count: 16)
        descriptor.voiceTitle = String(repeating: "界", count: 160)
        descriptor.year = String(repeating: "界", count: 100)
        descriptor.stream?.referer = "https://cdn.test/" + String(repeating: "a", count: 2000)
        XCTAssertNil(try descriptor.fittingWireBudget().stream)
    }

    func testHintPlaylistSignatureAndPathClassification() {
        for text in ["#EXTM3U\n", "\u{feff} \n\t#EXTM3U\n"] {
            XCTAssertTrue(WatchHintProbe.hasPlaylistSignature(Data(text.utf8)))
        }
        for text in ["<html>#EXTM3U", "#EXT", "", "#EXTM3X"] {
            XCTAssertFalse(WatchHintProbe.hasPlaylistSignature(Data(text.utf8)))
        }
        XCTAssertTrue(WatchHintProbe.isPlaylist(URL(string: "https://cdn.test/a.M3U8?token=secret")!))
        XCTAssertFalse(WatchHintProbe.isPlaylist(URL(string: "https://cdn.test/a.mp4?token=secret")!))
    }

    func testReceivingHistoryKeepsBookmarkAndDoesNotNeedAStream() throws {
        let media = try fixtures().catalogDescriptor
        var items: [DownloadItem] = []
        let record = try XCTUnwrap(WatchHistory.record(media, in: &items, directory: nil))
        XCTAssertEqual(record.status, .streamed); XCTAssertNil(record.streamURL)
        XCTAssertEqual(record.spec?.pageURL, media.pageURL)
        XCTAssertEqual(items.count, 1)
        items[0].playbackPosition = 987
        items[0].watched = true
        var withHint = media
        withHint.stream = WatchStreamHint(url: "https://cdn.test/video.m3u8?token=temporary", referer: "https://site.test/embed")
        let updated = try XCTUnwrap(WatchHistory.record(withHint, in: &items, directory: nil))
        XCTAssertEqual(updated.id, record.id); XCTAssertEqual(items.count, 1)
        XCTAssertEqual(updated.playbackPosition, 987); XCTAssertEqual(updated.watched, true)
        XCTAssertEqual(updated.streamURL?.absoluteString, withHint.stream?.url)
        XCTAssertEqual(updated.streamReferer?.absoluteString, withHint.stream?.referer)
        items[0].status = .completed
        XCTAssertEqual(WatchHistory.record(media, in: &items, directory: nil)?.status, .completed)
        XCTAssertEqual(items[0].streamURL?.absoluteString, withHint.stream?.url, "A missing hint must not erase a known URL")
        XCTAssertNil(WatchHistory.record(try fixtures().localDescriptor, in: &items, directory: nil))
        XCTAssertEqual(items.count, 1)
        let restored = try JSONDecoder().decode([DownloadItem].self, from: JSONEncoder().encode(items))
        XCTAssertEqual(restored[0].id, record.id); XCTAssertEqual(restored[0].playbackPosition, 987)
    }

    func testHintProbeHTTPStatusSignatureRefererAndRange() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WatchProbeProtocol.self]
        for path in ["good.m3u8", "bom.m3u8", "range.mp4", "whole.mp4", "stored.m3u8"] {
            let ok = await WatchHintProbe.check(WatchStreamHint(url: "https://cdn.test/\(path)", referer: "https://site.test/embed?mode=1"), configuration: configuration, timeout: path == "stored.m3u8" ? 3 : 5)
            XCTAssertTrue(ok, path)
        }
        for path in ["html.m3u8", "partial.m3u8", "missing.m3u8", "missing.mp4"] {
            let ok = await WatchHintProbe.check(WatchStreamHint(url: "https://cdn.test/\(path)", referer: "https://site.test/embed?mode=1"), configuration: configuration)
            XCTAssertFalse(ok, path)
        }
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

    func testSyncLogWritesAHeaderPerFilmAndReadableSamples() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = WatchSyncLog(directory: directory)
        let room = 1_797_167_065_000.0   // 2026-12-13T13:04:25Z
        log.sample(roomMs: room, position: 754.5674, errorMs: -12.2, rate: 1, ahead: 23.42, title: "Фильм")
        log.sample(roomMs: room + 5_000, position: 759.6, errorMs: 340, rate: 1.03, ahead: 20, title: "Фильм")
        log.note("⏸ подгрузка видео на \(WatchSyncLog.clock(3725.5))")
        log.flush()
        let lines = try String(contentsOf: log.file, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 4)
        XCTAssertTrue(lines[0].contains("▶ Mac: совместный просмотр «Фильм»"))
        XCTAssertTrue(lines[1].hasSuffix("комната 13:04:25Z  фильм 00:12:34.567  отставание −12 мс  скорость 1.000  буфер 23.4 с"), lines[1])
        XCTAssertTrue(lines[2].contains("комната 13:04:30Z") && lines[2].contains("отставание +340 мс"), lines[2])
        XCTAssertTrue(lines[3].hasSuffix("на 01:02:05.500"), lines[3])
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

private final class WatchProbeProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Referer"), "https://site.test/embed?mode=1")
        XCTAssertLessThanOrEqual(request.timeoutInterval, 5)
        let name = url.lastPathComponent
        if name == "stored.m3u8" { XCTAssertEqual(request.timeoutInterval, 3) }
        if url.pathExtension == "mp4" { XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=0-0") }
        else { XCTAssertNil(request.value(forHTTPHeaderField: "Range")) }
        let status = name.hasPrefix("missing") ? 403 : name == "partial.m3u8" || name == "range.mp4" ? 206 : 200
        let text = name == "bom.m3u8" ? "\u{feff} \n#EXTM3U\n" : name == "html.m3u8" ? "<html>expired</html>" : "#EXTM3U\n"
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(text.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
