import AVFoundation
import XCTest
@testable import RezkaloadCore

final class CollapsTests: XCTestCase {
    private let embed = URL(string: "https://api.datavex.ws/embed/kp/1")!
    private let card = URL(string: "https://clone.example/film.html")!
    private let movie = #"""
    <script>
    function makePlayer(opts) { launch(opts); }
    makePlayer({
        blocked: false,
        title: "Фильм с \"кавычками\"",
        poster: 'data:image/gif;base64,abcd',
        source: {
            dash: "https://cdn.example/dash.mpd",
            hls: "https://cdn.example/master.m3u8?token=fixture",
            audio: {"names":["Дубляж","Дубляж","Оригинал"],"order":[0,7,19]},
            cc: [{"url":"/subs/eng.vtt","name":"Eng. full - 1"}]
        },
        extensions: { next: function () { return "}{[],\""; } }
    });
    </script>
    """#
    private let master = """
    #EXTM3U
    #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="main",NAME="rus0",DEFAULT=YES,URI="/index-a1.m3u8"
    #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="main",NAME="def7",DEFAULT=NO,URI="https://audio.example/index-a2.m3u8?token=audio"
    #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="main",NAME="eng19",DEFAULT=NO,URI="/index-a3.m3u8"
    #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="failover",NAME="def7",URI="https://backup.example/a.m3u8"
    #EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1280x720,AUDIO="main"

    index-v1.m3u8
    #EXT-X-STREAM-INF:BANDWIDTH=3000000,RESOLUTION=1280x720,AUDIO="failover"
    https://backup.example/v.m3u8
    #EXT-X-STREAM-INF:BANDWIDTH=650000,RESOLUTION=640x360,AUDIO="main"
    index-v2.m3u8
    #EXT-X-STREAM-INF:BANDWIDTH=500000,RESOLUTION=640x360,AUDIO="main"
    index-v2-low.m3u8
    """

    func testMovieAndVoicePayload() throws {
        let config = try CollapsEmbed(html: movie, url: embed)
        XCTAssertEqual(config.title, "Фильм с \"кавычками\"")
        XCTAssertEqual(config.nodes.map(\.title), ["Дубляж", "Дубляж (2)", "Оригинал"])
        let voice = try decode(config.nodes[1])
        XCTAssertEqual(voice.audio, 7)
        XCTAssertEqual(voice.hls.absoluteString, "https://cdn.example/master.m3u8?token=fixture")
        XCTAssertEqual(voice.subtitles.first?.url.absoluteString, "https://api.datavex.ws/subs/eng.vtt")
        XCTAssertEqual(voice.subtitles.first?.label, "Eng. full - 1")
        XCTAssertFalse(config.blocked)
        XCTAssertNil(voice.duration)
    }

    func testSeriesSortsAndSkipsUnavailableFolders() throws {
        let series = #"""
        <title>Сериал (3 сезон) - 1 серия</title>
        <script>makePlayer({ playlist: { current: { season: 3, episode: "1" }, seasons: [
          {"season":3,"episodes":[{"episode":"1","hls":"https://cdn.example/3.m3u8","audio":{"names":["Дубляж"],"order":[0]}}]},
          {"season":4,"episodes":[{"episode":"1","blocked":true,"hls":"https://cdn.example/4.m3u8","audio":{"names":["Дубляж"],"order":[0]}}]},
          {"season":2,"blocked":true},
          {"season":1,"episodes":[{"episode":"12","hls":"https://cdn.example/12.m3u8","audio":{"names":["Дубляж"],"order":[0]}},
                                    {"episode":"2","hls":"https://cdn.example/2.m3u8","audio":{"names":["Дубляж"],"order":[0]},"duration":1403}]}
        ] } });</script>
        """#
        let config = try CollapsEmbed(html: series, url: embed)
        XCTAssertEqual(config.title, "Сериал")
        XCTAssertEqual(config.nodes.map(\.title), ["Сезон 1", "Сезон 3"])
        let paths = CatalogTree.episodePaths(config.nodes)
        XCTAssertEqual(paths.map { $0.map(\.title) }, [["Сезон 1", "Серия 2"], ["Сезон 1", "Серия 12"], ["Сезон 3", "Серия 1"]])
        XCTAssertEqual(try decode(XCTUnwrap(paths[0].last?.folder?.first)).duration, 1403)
        let spec = DownloadSpec(pageURL: embed, title: config.title, year: "", folderTitles: paths[0].map(\.title),
                                voiceTitle: "Дубляж", qualityHeight: 360)
        XCTAssertEqual(spec.episodeCode, "S01E02")
        XCTAssertEqual(spec.outputLocation.folders, ["Сериал", "Сезон 01"])
    }

    func testCardDetectionAndCinemarPriority() throws {
        let frame = "<iframe data-src='//api.datavex.ws/embed/movie/1?a=b&amp;c=d'></iframe>"
        let catalog = try CinemarProvider.metadata(html: "<h1>Фильм (2026)</h1>" + frame, url: card)
        XCTAssertEqual(catalog.embedURL?.absoluteString, "https://api.datavex.ws/embed/movie/1?a=b&c=d")
        XCTAssertEqual(catalog.title, "Фильм")
        XCTAssertEqual(catalog.year, "2026")
        let combined = frame + "<iframe data-src='https://datavex.ws/embed/movie/2' src='https://cinemar.cc/1'></iframe>"
        XCTAssertEqual(try CinemarProvider.metadata(html: combined, url: card).embedURL?.host, "cinemar.cc")
        for notEmbed in ["https://datavex.ws.fake.example/embed/movie/1", "https://api.datavex.ws/not-embed/1"] {
            XCTAssertThrowsError(try CinemarProvider.metadata(html: "<iframe src='\(notEmbed)'></iframe>", url: card)) {
                XCTAssertTrue($0 is PlayerlessPage)
            }
        }
    }

    func testMasterSelectsAnExplicitRenditionAndDeduplicatesVariants() throws {
        let url = URL(string: "https://cdn.example/dir/master.m3u8")!
        let variants = try HLSParser.qualities(master, url: url, audioOrder: 7)
        XCTAssertEqual(variants.map(\.height), [720, 360])
        XCTAssertEqual(variants.map(\.url.path), ["/dir/index-v1.m3u8", "/dir/index-v2.m3u8"])
        XCTAssertEqual(variants.map { $0.audioURL?.absoluteString }, Array(repeating: "https://audio.example/index-a2.m3u8?token=audio", count: 2))
        XCTAssertThrowsError(try HLSParser.qualities(master, url: url, audioOrder: 3))
        XCTAssertThrowsError(try HLSParser.qualities(master, url: url)) {
            XCTAssertEqual(($0 as? MediaFailure)?.preventsContinuation, true)
        }
    }

    func testCardAndDirectEmbedResolveToSameAudioAndSubtitles() async throws {
        let http = CollapsTestHTTP.client { [card, embed, movie, master] request in
            switch request.url {
            case card:
                return (200, Data("<h1>Фильм (2024)</h1><iframe src='\(embed)'></iframe>".utf8))
            case embed:
                XCTAssertTrue([nil, card.absoluteString].contains(request.value(forHTTPHeaderField: "Referer")))
                return (200, Data(movie.utf8))
            default:
                XCTAssertEqual(request.url?.absoluteString, "https://cdn.example/master.m3u8?token=fixture")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Referer"), embed.absoluteString)
                XCTAssertNil(request.value(forHTTPHeaderField: "Origin"))
                return (200, Data(master.utf8))
            }
        }
        let provider = CinemarProvider(http: http, mirrors: MirrorCache())
        let fromCard = try await provider.catalog(at: card)
        let direct = try await provider.catalog(at: embed)
        XCTAssertEqual(fromCard.title, "Фильм")
        XCTAssertEqual(fromCard.year, "2024")
        XCTAssertEqual(direct.title, "Фильм с \"кавычками\"")
        for catalog in [fromCard, direct] {
            let source = try await provider.source(catalog: catalog, voice: catalog.nodes[1])
            XCTAssertEqual(source.quality(closestTo: 360)?.audioURL?.host, "audio.example")
            XCTAssertEqual(source.subtitles.first?.code, "eng")
        }
    }

    func testBlockedEmbedFallsBackToTheSameFilm() async throws {
        let blocked = movie.replacingOccurrences(of: "blocked: false", with: "blocked: true")
        let config = try CollapsEmbed(html: blocked, url: embed)
        XCTAssertTrue(config.blocked)
        XCTAssertTrue(config.nodes.isEmpty)
        let searchSite = URL(string: "https://search.example")!
        let found = searchSite.appendingPathComponent("found.html")
        let http = CollapsTestHTTP.client { [card, embed] request in
            switch request.url {
            case card: return (200, Data("<h1>Фильм (2024)</h1><iframe src='\(embed)'></iframe>".utf8))
            case embed: return (200, Data(blocked.utf8))
            case found: return (200, Data("<h1>Фильм (2024)</h1><iframe src='https://cinemar.cc/fixture'></iframe>".utf8))
            default:
                if request.url?.host == "cinemar.cc" {
                    return (200, Data(#"Cinemar({"file":[{"id":"voice","title":"Дубляж","data":"fixture"}]})"#.utf8))
                }
                XCTAssertEqual(request.url?.host, searchSite.host)
                return (200, Data("""
                <div class="b-content__inline_item" data-url="\(found)">
                <div class="b-content__inline_item-link"><a href="\(found)">Фильм</a><div>2024, драма</div></div></div>
                """.utf8))
            }
        }
        let provider = CinemarProvider(http: http, mirrors: MirrorCache())
        do { _ = try await provider.catalog(at: card); XCTFail("Expected a PlayerlessPage without fallback") }
        catch let missing as PlayerlessPage { XCTAssertTrue(missing.removed); XCTAssertEqual(missing.title, "Фильм") }
        let result = try await provider.catalog(at: card, fallbackSite: searchSite)
        XCTAssertEqual(result.pageURL, found)
        XCTAssertEqual(result.foundFor, card)
        XCTAssertEqual(result.nodes.map(\.title), ["Дубляж"])
    }

    func testSyntheticStreamMasterAndCodableBackwardCompatibility() throws {
        let legacy = Data(#"{"id":"old","title":"Фильм","url":"https://cdn.example/video.m3u8","subtitles":[]}"#.utf8)
        let old = try JSONDecoder().decode(StreamItem.self, from: legacy)
        XCTAssertNil(old.audioURL)
        XCTAssertNil(SplitAudioResourceLoader.playlist(for: old))
        let stream = StreamItem(id: "new", title: "Фильм", url: old.url, qualityHeight: 360,
                                audioURL: URL(string: "https://audio.example/dub.m3u8?a=b&c=d"),
                                audioTitle: "Дубляж \"2\"\n", qualityWidth: 640, bandwidth: 650_000)
        XCTAssertEqual(try JSONDecoder().decode(StreamItem.self, from: JSONEncoder().encode(stream)), stream)
        let playlist = try XCTUnwrap(SplitAudioResourceLoader.playlist(for: stream))
        XCTAssertTrue(playlist.contains("RESOLUTION=640x360,AUDIO=\"a\""))
        XCTAssertTrue(playlist.contains("DEFAULT=YES,AUTOSELECT=YES,URI=\"https://audio.example/dub.m3u8?a=b&c=d\""))
        XCTAssertEqual(playlist.split(separator: "\n").last, "https://cdn.example/video.m3u8")
    }

    private func decode(_ node: CatalogNode) throws -> CollapsEmbed.Voice {
        try JSONDecoder().decode(CollapsEmbed.Voice.self, from: Data(XCTUnwrap(node.data).utf8))
    }
}

final class CollapsTestHTTP: URLProtocol, @unchecked Sendable {
    // Tests run with one fixture-backed handler per session setup.
    private static let lock = NSLock()
    private static var response: ((URLRequest) -> (Int, Data))?

    static func client(_ respond: @escaping (URLRequest) -> (Int, Data)) -> HTTPClient {
        lock.lock()
        response = respond
        lock.unlock()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Self.self]
        return HTTPClient(session: URLSession(configuration: config))
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        let respond = Self.response
        Self.lock.unlock()
        guard let url = request.url, let (status, data) = respond?(request),
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
