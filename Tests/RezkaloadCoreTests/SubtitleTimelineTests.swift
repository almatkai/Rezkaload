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
        XCTAssertTrue(tracks.contains { $0.label == "Русский" })
    }
}
