import XCTest
@testable import RezkaloadCore

final class CoreTests: XCTestCase {
    private func fixture(_ name: String) throws -> String {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures"))
        return try String(contentsOf: url, encoding: .utf8)
    }
    private let base = URL(string: "https://cdn.example/path/media.m3u8")!

    func testMovieMetadataAndSixVoicesWithoutEpisodes() throws {
        let page = try CinemarProvider.metadata(html: fixture("movie-page.html"), url: base)
        XCTAssertEqual(page.title, "Шёпот за окном")
        XCTAssertEqual(page.originalTitle, "The Whisper Man")
        XCTAssertEqual(page.year, "2026")
        XCTAssertNotNil(page.posterURL)
        let nodes = try CinemarProvider.catalogNodes(html: fixture("movie-embed.html"))
        XCTAssertEqual(nodes.count, 6)
        XCTAssertTrue(nodes.allSatisfy { !$0.isFolder })
        XCTAssertEqual(nodes.last?.title, "English (Original)")
        XCTAssertFalse(nodes.map(\.title).contains { $0.contains("<img") })
    }

    func testCompleteSeriesTreeAndCodecRotations() throws {
        let nodes = try CinemarProvider.catalogNodes(html: fixture("series-embed.html"))
        XCTAssertEqual(nodes.count, 8)
        let episodes = nodes.flatMap { $0.folder ?? [] }
        XCTAssertEqual(episodes.count, 73)
        XCTAssertEqual(episodes.flatMap { $0.folder ?? [] }.count, 219)
        XCTAssertEqual(nodes[0].folder?[0].folder?[0].title, "Дубляж (РенТВ)")
        let expected = try JSONDecoder().decode([CatalogNode].self, from: Data(fixture("series-catalog.json").utf8))
        XCTAssertEqual(nodes.map(\.id), expected.map(\.id))
    }

    func testSmallCodecChunkAndMalformedData() throws {
        XCTAssertEqual(try CinemarProvider.decodeCatalog("#235W10="), Data("[]".utf8))
        XCTAssertThrowsError(try CinemarProvider.decodeCatalog("#2xxinvalid"))
        XCTAssertThrowsError(try CinemarProvider.catalogNodes(html: "<script>Cinemar({\"file\":\"not-a-playlist\"})</script>"))
        XCTAssertThrowsError(try CinemarProvider.catalogNodes(html: "<script>Cinemar({\"file\":[{\"id\":\"1\",\"title\":\"empty\"}]})</script>"))
    }

    func testJSONExtractionHandlesEscapedQuotesAndBraces() throws {
        let json = #"{"file":[],"title":"a } \" b","nested":{"v":1}}"#
        let extracted = try HTML.jsonArgument(after: "Cinemar(", in: "<script>Cinemar(\(json));other()</script>")
        XCTAssertEqual(String(decoding: extracted, as: UTF8.self), json)
        XCTAssertThrowsError(try HTML.jsonArgument(after: "Cinemar(", in: "Cinemar({\"v\":1"))
    }

    func testLazyIframeAndRelativePosterAndEntities() throws {
        let html = """
        <script type='application/ld+json'>{"@graph":[{"@type":"Movie","name":"Film","alternateName":"Original","dateCreated":"2020-01-01","image":"/poster.jpg","video":{"embedUrl":"https://cinemar.cc/embed/2/x"}}]}</script>
        <h1>Фильм &amp; &#x41;</h1><iframe data-src='//cinemar.cc/embed/2/x?one=1&amp;two=2'></iframe>
        """
        let catalog = try CinemarProvider.metadata(html: html, url: base)
        XCTAssertEqual(catalog.title, "Фильм & A")
        XCTAssertEqual(catalog.posterURL?.absoluteString, "https://cdn.example/poster.jpg")
        XCTAssertEqual(catalog.embedURL?.query, "one=1&two=2")
        XCTAssertThrowsError(try CinemarProvider.metadata(html: "<h1>Film</h1><iframe src='https://cinemar.cc.evil.test/a'></iframe>", url: base))
    }

    func testMasterPreservesAudioAndResolvesAgainstFinalURL() throws {
        let qualities = try HLSParser.qualities(fixture("master.m3u8"), url: base)
        XCTAssertEqual(qualities.map(\.height), [1080, 720, 480, 360, 240])
        XCTAssertEqual(qualities[1].url.absoluteString, "https://cdn.example/path/720.mp4:hls:manifest-v1-a4.m3u8")
        XCTAssertEqual(qualities[1].bandwidth, 2_692_000)
        let attributes = HLSParser.attributes(#"#EXT-X-STREAM-INF:BANDWIDTH=42,CODECS="avc1.4d,aac",RESOLUTION=1280x720"#)
        XCTAssertEqual(attributes["CODECS"], "avc1.4d,aac")
        let plain = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=12,RESOLUTION=640x360\n./360.mp4:hls:manifest.m3u8"
        XCTAssertTrue(try HLSParser.qualities(plain, url: base)[0].url.absoluteString.hasSuffix("manifest.m3u8"))
    }

    func testMediaHasExactSegmentCountAndDuration() throws {
        let text = try fixture("media.m3u8")
        let media = try HLSParser.media(text, url: base)
        XCTAssertEqual(media.segments.count, 617)
        XCTAssertEqual(media.duration, 3697.173, accuracy: 0.001)
        XCTAssertEqual(media.segments.last?.duration, 1.173)
        XCTAssertTrue(media.segments.last!.url.absoluteString.hasSuffix("seg-617-v1-a4.ts"))
        XCTAssertEqual(try HLSParser.qualities(text, url: base).count, 1)
    }

    func testUnsupportedOrTruncatedPlaylistsFailExplicitly() {
        let suffix = "\n#EXTINF:6,\n./seg.ts\n#EXT-X-ENDLIST"
        for tag in ["#EXT-X-KEY:METHOD=AES-128,URI=\"key\"", "#EXT-X-MAP:URI=\"init.mp4\"", "#EXT-X-BYTERANGE:20@0", "#EXT-X-DISCONTINUITY", "#EXT-X-GAP"] {
            XCTAssertThrowsError(try HLSParser.media("#EXTM3U\n" + tag + suffix, url: base))
        }
        XCTAssertThrowsError(try HLSParser.media("#EXTM3U\n#EXTINF:6,\nseg.ts", url: base))
        XCTAssertThrowsError(try HLSParser.media("#EXTM3U\n#EXTINF:nan,\nseg.ts\n#EXT-X-ENDLIST", url: base))
        XCTAssertThrowsError(try HLSParser.media("#EXTM3U\n#EXTINF:6,\n#EXT-X-ENDLIST", url: base))
        XCTAssertThrowsError(try HLSParser.qualities("<html>Error</html>", url: base))
        XCTAssertThrowsError(try HLSParser.qualities("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=12,AUDIO=\"separate\"\nstream.m3u8", url: base))
    }

    func testURLsAndFilenames() throws {
        XCTAssertThrowsError(try HTTPClient.webURL("file:///etc/passwd"))
        XCTAssertThrowsError(try HTTPClient.webURL("https://user:password@example.com/a"))
        XCTAssertEqual("../../A:B\nC".safeFilename, ".. .. A B C")
        XCTAssertEqual("".safeFilename, "Видео")
        XCTAssertLessThanOrEqual(String(repeating: "🎬", count: 200).safeFilename.utf8.count, 220)
    }

    func testPublishDoesNotOverwriteExistingFile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let existing = folder.appendingPathComponent("Movie.ts")
        try Data("existing".utf8).write(to: existing)
        let partial = folder.appendingPathComponent("partial")
        try Data("new".utf8).write(to: partial)
        let result = try HLSDownloader.publish(partial, directory: folder, name: "Movie")
        XCTAssertEqual(result.lastPathComponent, "Movie (2).ts")
        XCTAssertEqual(try Data(contentsOf: existing), Data("existing".utf8))
        XCTAssertEqual(try Data(contentsOf: result), Data("new".utf8))
    }

    func testPreviousHistoryDecodesWithNewOptionalFields() throws {
        let json = #"[{"id":"00000000-0000-0000-0000-000000000001","url":"https://example.com/seg-1.ts","movieName":"Old movie","status":"Completed","progress":100,"filePath":"file:///tmp/old.ts","directory":"/tmp","timeSpend":"00:05:00","downloadedDate":740000000,"isSelected":false}]"#
        let items = try JSONDecoder().decode([DownloadItem].self, from: Data(json.utf8))
        XCTAssertEqual(items[0].status, .completed)
        XCTAssertEqual(items[0].filePath?.path, "/tmp/old.ts")
        XCTAssertNil(items[0].errorMessage)
        XCTAssertNil(items[0].directoryBookmark)
        XCTAssertEqual(try JSONDecoder().decode([DownloadItem].self, from: JSONEncoder().encode(items))[0].movieName, "Old movie")
    }

    // Opt-in live smoke test: never depend on an external site for normal unit tests.
    func testLiveFilmAndSelectedVoices() async throws {
        guard let value = ProcessInfo.processInfo.environment["REZKALOAD_LIVE_URL"] else {
            throw XCTSkip("Set REZKALOAD_LIVE_URL to test a real public page.")
        }
        let provider = CinemarProvider()
        let catalog = try await provider.catalog(at: HTTPClient.webURL(value))
        XCTAssertFalse(catalog.title.isEmpty)
        XCTAssertNotNil(catalog.posterURL)
        XCTAssertTrue(catalog.nodes.allSatisfy { !$0.isFolder })
        let voices = [try XCTUnwrap(catalog.nodes.first), try XCTUnwrap(catalog.nodes.last)]
        for voice in voices {
            let source = try await provider.source(catalog: catalog, voice: voice)
            XCTAssertFalse(source.qualities.isEmpty)
            XCTAssertGreaterThan(source.duration ?? 0, 0)
            let response = try await provider.http.document(source.qualities[0].url, referer: source.referer)
            let playlist = try HLSParser.media(response.text, url: response.url)
            XCTAssertGreaterThan(playlist.segments.count, 0)
            print("LIVE: \(catalog.title), \(voice.title), \(source.qualities.map(\.label)), \(playlist.segments.count) segments")
            if ProcessInfo.processInfo.environment["REZKALOAD_LIVE_SEGMENT"] == "1", voice.id == voices[0].id {
                let lowest = try XCTUnwrap(source.qualities.last)
                let lowDocument = try await provider.http.document(lowest.url, referer: source.referer)
                let lowPlaylist = try HLSParser.media(lowDocument.text, url: lowDocument.url)
                let segment = try XCTUnwrap(lowPlaylist.segments.first)
                let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".ts")
                defer { try? FileManager.default.removeItem(at: temporary) }
                try await provider.http.segment(segment.url, referer: source.referer, destination: temporary)
                try HLSDownloader.validateTransportStream(temporary)
                print("LIVE SEGMENT: \(lowest.label), verified MPEG-TS")
            }
        }
    }
}
