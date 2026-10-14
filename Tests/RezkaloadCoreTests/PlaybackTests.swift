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

    func testStreamItemHttpHeadersIncludeUserAgentAndReferer() {
        let streamWithReferer = StreamItem(
            id: "1",
            title: "Movie",
            url: URL(string: "https://example.com/video.m3u8")!,
            referer: URL(string: "https://cinemar.cc/embed/1")!,
            duration: 7200,
            qualityHeight: 1080
        )
        XCTAssertEqual(streamWithReferer.httpHeaders["Referer"], "https://cinemar.cc/embed/1")
        XCTAssertTrue(streamWithReferer.httpHeaders["User-Agent"]?.contains("Safari") == true)

        let streamWithoutReferer = StreamItem(
            id: "2",
            title: "Direct",
            url: URL(string: "https://example.com/direct.m3u8")!
        )
        XCTAssertNil(streamWithoutReferer.httpHeaders["Referer"])
        XCTAssertNotNil(streamWithoutReferer.httpHeaders["User-Agent"])
    }

    func testStreamResumeStoreSaveAndRetrieve() {
        let suite = "test-stream-resume-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let streamId = "stream-test-1"
        XCTAssertNil(StreamResumeStore.position(for: streamId, duration: 1800, defaults: defaults))

        StreamResumeStore.save(for: streamId, position: 120, duration: 1800, defaults: defaults)
        XCTAssertEqual(StreamResumeStore.position(for: streamId, duration: 1800, defaults: defaults), 120)

        // Clear removes the bookmark
        StreamResumeStore.clear(for: streamId, defaults: defaults)
        XCTAssertNil(StreamResumeStore.position(for: streamId, duration: 1800, defaults: defaults))
    }

    func testStreamResumeStoreFinishedPositionReturnsNil() {
        let suite = "test-stream-resume-finished-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let streamId = "stream-test-finished"
        // Near the end (>95%)
        StreamResumeStore.save(for: streamId, position: 1750, duration: 1800, defaults: defaults)
        XCTAssertNil(StreamResumeStore.position(for: streamId, duration: 1800, defaults: defaults))

        // Just started (<5s)
        StreamResumeStore.save(for: streamId, position: 3, duration: 1800, defaults: defaults)
        XCTAssertNil(StreamResumeStore.position(for: streamId, duration: 1800, defaults: defaults))
    }

    func testStreamDownloadItemPreservesBookmarkWhenQueuedForDownload() throws {
        let spec = DownloadSpec(pageURL: URL(string: "https://example.com/movie.html")!,
                                title: "Movie", year: "2024", folderTitles: [], voiceTitle: "Dub", qualityHeight: 1080)
        let streamURL = URL(string: "https://example.com/stream.m3u8")!
        let referer = URL(string: "https://example.com/embed")!
        var item = DownloadItem(streamSpec: spec, streamURL: streamURL, referer: referer, directoryURL: nil)

        XCTAssertEqual(item.status, .streamed)
        XCTAssertEqual(item.displayState, .streamed)
        XCTAssertEqual(item.displayState.symbol, "play.circle.fill")
        XCTAssertEqual(item.displayState.label, "Онлайн-просмотр")
        XCTAssertFalse(item.status.isActive)

        // Save position while streaming
        item.playbackPosition = 900
        item.playbackDuration = 1800

        // User decides to download for offline viewing
        item.status = .queued
        item.directory = "/tmp"

        XCTAssertEqual(item.playbackPosition, 900)
        XCTAssertEqual(item.playbackDuration, 1800)

        // Encode and decode roundtrip
        let data = try JSONEncoder().encode([item])
        let decoded = try JSONDecoder().decode([DownloadItem].self, from: data)[0]

        XCTAssertEqual(decoded.playbackPosition, 900)
        XCTAssertEqual(decoded.playbackDuration, 1800)
        XCTAssertEqual(decoded.streamURL, streamURL)
        XCTAssertEqual(decoded.streamReferer, referer)
    }
}

final class FloatingWindowGeometryTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 0, width: 1440, height: 875)
    private let frame = CGRect(x: 500, y: 300, width: 400, height: 225)

    func testWindowFollowsTheFingers() {
        // Natural scrolling: fingers right and up give positive x, negative y deltas.
        let natural = FloatingWindowGeometry.moved(frame, scrollDeltaX: 30, scrollDeltaY: -20, natural: true, screens: [screen])
        XCTAssertEqual(natural.origin, CGPoint(x: 530, y: 320))
        // Classic scrolling reports the same finger motion with opposite signs.
        let classic = FloatingWindowGeometry.moved(frame, scrollDeltaX: -30, scrollDeltaY: 20, natural: false, screens: [screen])
        XCTAssertEqual(classic.origin, CGPoint(x: 530, y: 320))
        XCTAssertEqual(natural.size, frame.size)
    }

    func testWindowStaysOnScreen() {
        let moved = FloatingWindowGeometry.moved(frame, scrollDeltaX: 5000, scrollDeltaY: 5000, natural: true, screens: [screen])
        XCTAssertEqual(moved.origin, CGPoint(x: 1040, y: 0))
    }

    func testWindowCrossesToAnotherDisplayWithItsCenter() {
        let right = CGRect(x: 1440, y: 0, width: 1920, height: 1055)
        let start = CGRect(x: 1000, y: 300, width: 400, height: 225)
        // The video can straddle an adjacent boundary without snapping.
        let edge = FloatingWindowGeometry.moved(start, scrollDeltaX: 100, scrollDeltaY: 0, natural: true, screens: [screen, right])
        XCTAssertEqual(edge.minX, 1100)
        // The center crossed: the window continues smoothly on the second display.
        let crossed = FloatingWindowGeometry.moved(start, scrollDeltaX: 300, scrollDeltaY: 0, natural: true, screens: [screen, right])
        XCTAssertEqual(crossed.minX, 1300)
    }

    func testSmallGestureDeltasCanCrossAdjacentDisplayBoundary() {
        let right = CGRect(x: 1440, y: 0, width: 1920, height: 1055)
        var value = CGRect(x: 1000, y: 300, width: 400, height: 225)
        for _ in 0..<100 {
            value = FloatingWindowGeometry.moved(value, scrollDeltaX: 5, scrollDeltaY: 0, natural: true, screens: [screen, right])
        }
        XCTAssertEqual(value.minX, 1500, "Clamping each small delta must not trap the player on the first screen")
    }

    func testPinchScalesAroundCenterKeepingAspect() {
        let bigger = FloatingWindowGeometry.resized(frame, scale: 1.5, aspect: 16 / 9, screens: [screen])
        XCTAssertEqual(bigger.width, 600)
        XCTAssertEqual(bigger.height, 337.5)
        XCTAssertEqual(bigger.midX, frame.midX)
        XCTAssertEqual(bigger.midY, frame.midY)
        let tiny = FloatingWindowGeometry.resized(frame, scale: 0.1, aspect: 16 / 9, screens: [screen])
        XCTAssertEqual(tiny.width, FloatingWindowGeometry.minWidth)
        let huge = FloatingWindowGeometry.resized(frame, scale: 10, aspect: 16 / 9, screens: [screen])
        XCTAssertLessThanOrEqual(huge.height, screen.height)
        XCTAssertTrue(screen.contains(huge))
    }

    func testFirstAppearanceInBottomRightCorner() {
        let frame = FloatingWindowGeometry.initial(aspect: 16 / 9, screen: screen)
        XCTAssertEqual(frame.maxX, screen.maxX - FloatingWindowGeometry.margin)
        XCTAssertEqual(frame.minY, FloatingWindowGeometry.margin)
        XCTAssertEqual(frame.width, FloatingWindowGeometry.defaultWidth)
    }
}
