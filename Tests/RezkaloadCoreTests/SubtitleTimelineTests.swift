import XCTest
@testable import RezkaloadCore

final class SubtitleTimelineTests: XCTestCase {
    func testFormatsAndOverlappingCues() {
        let cues = Subtitles.parse("\u{FEFF}WEBVTT\r\n\r\n00:01.000 --> 00:10.000 align:center\r\n<b>A &amp; B</b>\r\n\r\n2\r\n00:00:02,000 --> 00:00:03,000\r\n{\\an8}Second\r\n")
        let timeline = SubtitleTimeline(cues)
        XCTAssertEqual(cues.map(\.text), ["A & B", "Second"])
        XCTAssertEqual(timeline.active(at: 2).count, 2)
        XCTAssertEqual(timeline.active(at: 3).map(\.text), ["A & B"])
        XCTAssertTrue(timeline.active(at: 10).isEmpty)
        XCTAssertTrue(timeline.active(at: 0).isEmpty)
    }

    func testSidecarBoundaryAndHiddenFiles() {
        let video = URL(fileURLWithPath: "/tmp/S01E01.mp4")
        let names = [".S01E01.rus.srt", "S01E01.eng.srt", "S01E01.vtt", "S01E010.eng.srt", "Other.srt"]
        let tracks = Subtitles.sidecars(for: video, candidates: names.map { URL(fileURLWithPath: "/tmp/" + $0) })
        XCTAssertEqual(tracks.count, 3)
        XCTAssertEqual(tracks.first { $0.label == "Русский" }?.code, "rus")
        XCTAssertEqual(tracks.first { $0.url.pathExtension == "vtt" }?.label, "Субтитры")
    }

    func testUnorderedOverlapsHoursAndBrokenBlocks() {
        let srt = "3\n01:00:05,000 --> 01:00:09,000\nC\n\n1\n01:00:00,000 --> 01:00:10,000\nA\n\n"
            + "2\n01:00:02,500 --> 01:00:08,000\nB\nB2\n\n4\n01:00:20,000 --> broken\nX\n\n5\n00:00:01,000 --> 00:00:02,000\n\n"
        let timeline = SubtitleTimeline(Subtitles.parse(srt))
        XCTAssertEqual(timeline.cues.map(\.text), ["A", "B\nB2", "C"])
        XCTAssertEqual(timeline.active(at: 3606).map(\.text), ["A", "B\nB2", "C"])
        XCTAssertEqual(timeline.active(at: 3609.5).map(\.text), ["A"])
        XCTAssertTrue(timeline.active(at: .nan).isEmpty)
        XCTAssertTrue(Subtitles.parse("not subtitles").isEmpty)
    }

    func testSavedSRTReadsBackWithTheSameTiming() {
        let vtt = "WEBVTT\n\n00:01:19.261 --> 00:01:21.889\nПривет.\n"
        XCTAssertEqual(Subtitles.parse(Subtitles.srt(fromVTT: vtt)), Subtitles.parse(vtt))
    }

    func testLanguageChoice() {
        func option(_ code: String) -> SubtitleOption { SubtitleOption(code: code, label: code, url: URL(string: "https://x/\(code).vtt")!) }
        let all = ["deu", "eng", "rus"].map(option)
        XCTAssertEqual(Subtitles.preferred(all, saved: "ru", system: ["en-US"])?.code, "rus")
        XCTAssertEqual(Subtitles.preferred(all, saved: nil, system: ["en-US"])?.code, "eng")
        XCTAssertEqual(Subtitles.preferred(all, saved: "fr", system: ["kk-KZ"])?.code, "rus")
        XCTAssertEqual(Subtitles.preferred([option("ger")], saved: nil, system: ["kk"])?.code, "ger")
        XCTAssertNil(Subtitles.preferred([], saved: "ru", system: []))
        for pair in [("rus", "ru-RU"), ("eng", "en"), ("ukr", "uk"), ("ger", "deu"), ("fre", "fr")] {
            XCTAssertEqual(Subtitles.language(pair.0), Subtitles.language(pair.1))
        }
    }

    func testOldEncodingAndUTF8() {
        XCTAssertEqual(Subtitles.decode("Привет".data(using: .windowsCP1251)!), "Привет")
        XCTAssertEqual(Subtitles.decode(Data("Привет".utf8)), "Привет")
        XCTAssertEqual(Subtitles.decode("Привет".data(using: .utf16)!), "Привет")
    }

    func testPositionStaysInsideAndSurvivesResize() {
        let size = CGSize(width: 300, height: 40), bounds = CGSize(width: 1000, height: 500)
        XCTAssertEqual(SubtitlePosition.standard.frame(for: size, in: bounds), CGRect(x: 350, y: 35, width: 300, height: 40))
        let corner = SubtitlePosition.dragged(to: CGPoint(x: 5000, y: 5000), size: size, in: bounds)
        XCTAssertEqual(corner.frame(for: size, in: bounds), CGRect(x: 700, y: 460, width: 300, height: 40))
        let moved = SubtitlePosition.dragged(to: CGPoint(x: 400, y: 250), size: size, in: bounds)
        XCTAssertEqual(moved.frame(for: size, in: CGSize(width: 2000, height: 1000)), CGRect(x: 650, y: 500, width: 300, height: 40))
        XCTAssertEqual(SubtitlePosition.dragged(to: .zero, size: size, in: .zero), .standard)
    }
}
