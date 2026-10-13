import XCTest
@testable import RezkaloadCore

final class PlaybackTests: XCTestCase {
    func testResumeRequiresMeaningfulBookmark() {
        XCTAssertNil(PlaybackResume.position(saved: nil, duration: 1800))
        XCTAssertNil(PlaybackResume.position(saved: 0, duration: 1800))
        // Just started: not worth a bookmark.
        XCTAssertNil(PlaybackResume.position(saved: 3, duration: 1800))
        XCTAssertEqual(PlaybackResume.position(saved: 31, duration: 1800), 31)
    }

    func testResumeClearsNearTheEnd() {
        XCTAssertNil(PlaybackResume.position(saved: 95 * 60, duration: 100 * 60))
        XCTAssertNotNil(PlaybackResume.position(saved: 94.9 * 60, duration: 100 * 60))
    }

    func testFinishedCountsAsWatched() {
        XCTAssertTrue(PlaybackResume.isFinished(position: 1800, duration: 1800))
        XCTAssertTrue(PlaybackResume.isFinished(position: 1800 * 0.96, duration: 1800))
        XCTAssertFalse(PlaybackResume.isFinished(position: 1800 * 0.5, duration: 1800))
        // Without a known duration the player never marks watched on its own.
        XCTAssertFalse(PlaybackResume.isFinished(position: 1800, duration: nil))
    }

    func testClockFormat() {
        XCTAssertEqual(PlaybackResume.clock(0), "00:00")
        XCTAssertEqual(PlaybackResume.clock(245), "04:05")
        XCTAssertEqual(PlaybackResume.clock(3661), "1:01:01")
    }

    func testHistoryDecodesWithoutPlaybackFields() throws {
        // A v2 history without the new fields keeps decoding: they stay optional.
        let old = """
        [{"id":"11111111-1111-1111-1111-111111111111","url":"https://example.com/x.html",
          "movieName":"Тест","status":"Completed","progress":100,"directory":"/tmp",
          "timeSpend":"01:00","downloadedDate":700000000,"isSelected":false,"errorMessage":null}]
        """
        let items = try JSONDecoder().decode([DownloadItem].self, from: Data(old.utf8))
        XCTAssertNil(items.first?.playbackPosition)
        XCTAssertNil(items.first?.playbackDuration)

        var item = DownloadItem(url: "https://example.com/x.html", movieName: "Тест",
                                directoryURL: URL(fileURLWithPath: "/tmp"))
        item.playbackPosition = 42
        item.playbackDuration = 1800
        let data = try JSONEncoder().encode([item])
        let roundtrip = try JSONDecoder().decode([DownloadItem].self, from: data)
        XCTAssertEqual(roundtrip.first?.playbackPosition, 42)
        XCTAssertEqual(roundtrip.first?.playbackDuration, 1800)
    }
}
