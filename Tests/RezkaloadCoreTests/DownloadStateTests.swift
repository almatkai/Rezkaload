import XCTest
@testable import RezkaloadCore

final class DownloadStateTests: XCTestCase {
    private func item(_ status: DownloadItem.DownloadStatus) -> DownloadItem {
        let spec = DownloadSpec(pageURL: URL(string: "https://example.com/video.m3u8")!, title: "Film", year: "",
                                folderTitles: [], voiceTitle: nil, qualityHeight: 0)
        var result = DownloadItem(spec: spec, directoryURL: FileManager.default.temporaryDirectory, position: 1)
        result.status = status
        return result
    }

    func testInitialStatusIconsAreDistinctFromSelection() {
        var value = item(.paused)
        XCTAssertEqual(value.displayState, .paused)
        XCTAssertEqual(value.displayState.symbol, "pause.circle.fill")
        value.isSelected = true
        XCTAssertEqual(value.displayState, .paused, "Selection must not change the download's status")
        value.status = .downloading
        XCTAssertEqual(value.displayState, .downloading)
        value.status = .completed
        value.filePath = URL(fileURLWithPath: "/tmp/movie.mp4")
        XCTAssertEqual(value.displayState, .downloaded)
        value.watched = true
        XCTAssertEqual(value.displayState, .downloaded)
    }

    func testLostCacheAndFullErrorAreNotOrdinaryPauseOrRetry() {
        var value = item(.paused)
        value.recovery = .restartRequired
        XCTAssertEqual(value.displayState, .restartRequired)
        value.status = .failed
        value.recovery = .unavailable
        XCTAssertEqual(value.displayState, .unavailable)
        value.recovery = nil
        XCTAssertEqual(value.displayState, .retryableError)
        value.spec = nil
        XCTAssertEqual(value.displayState, .unavailable)
        value = item(.completed)
        XCTAssertEqual(value.displayState, .restartRequired)
    }

    func testRecoveryPersistsAndUnsupportedHLSIsTerminal() throws {
        var value = item(.failed)
        value.recovery = .unavailable
        let decoded = try JSONDecoder().decode(DownloadItem.self, from: JSONEncoder().encode(value))
        XCTAssertEqual(decoded.recovery, .unavailable)
        XCTAssertEqual(decoded.displayState, .unavailable)
        let encrypted = "#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI=\"key\"\n#EXTINF:1,\na.ts\n#EXT-X-ENDLIST"
        XCTAssertThrowsError(try HLSParser.media(encrypted, url: URL(string: "https://example.com/a.m3u8")!)) {
            XCTAssertEqual(($0 as? MediaFailure)?.preventsContinuation, true)
        }
    }
}
