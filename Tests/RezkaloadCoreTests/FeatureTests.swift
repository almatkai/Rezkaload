import AVFoundation
import XCTest
@testable import RezkaloadCore

final class FeatureTests: XCTestCase {
    private func fixture(_ name: String) throws -> URL {
        try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures"))
    }
    private func text(_ name: String) throws -> String { try String(contentsOf: fixture(name), encoding: .utf8) }
    private let page = URL(string: "https://lv.hdrezka.inc/serialy/4325-igra-prestolov.html")!

    private func spec(_ folders: [String], voice: String? = "Дубляж (РенТВ)") -> DownloadSpec {
        DownloadSpec(pageURL: page, title: "Игра престолов", year: "2011", folderTitles: folders,
                     voiceTitle: voice, qualityHeight: 1080)
    }

    func testSeriesFolderLayoutAndNames() {
        let episode = spec(["Сезон 1", "Серия 3"])
        XCTAssertEqual(episode.episodeCode, "S01E03")
        XCTAssertEqual(episode.outputLocation.folders, ["Игра престолов", "Сезон 01"])
        XCTAssertEqual(episode.outputLocation.name, "S01E03")
        XCTAssertEqual(episode.displayName, "Игра престолов (2011) — Сезон 1 — Серия 3 — Дубляж (РенТВ) — 1080p")
        var flat = episode
        flat.seriesFolders = false
        XCTAssertEqual(flat.outputLocation.folders, [])
        XCTAssertEqual(flat.outputLocation.name, episode.displayName)
        XCTAssertEqual(spec(["Серия 12"]).outputLocation.name, "E12")
        XCTAssertEqual(spec(["Серия 12"]).outputLocation.folders, ["Игра престолов"])
        let movie = spec([], voice: "Дубляж")
        XCTAssertNil(movie.episodeCode)
        XCTAssertEqual(movie.outputLocation.folders, [])
        XCTAssertEqual(spec(["Спецвыпуск"]).outputLocation.folders, [])
    }

    func testEpisodePathsAndVoiceLookupByTitle() throws {
        let html = try text("series-embed.html")
        let nodes = try CinemarProvider.catalogNodes(html: html)
        let paths = CatalogTree.episodePaths(nodes)
        XCTAssertEqual(paths.count, 73)
        XCTAssertEqual(paths[0].map(\.title), ["Сезон 1", "Серия 1"])
        let catalog = MediaCatalog(pageURL: page, embedURL: URL(string: "https://cinemar.cc/embed/1"), title: "Игра престолов",
                                   originalTitle: "", year: "2011", posterURL: nil, description: "", nodes: nodes, directURL: nil)
        XCTAssertEqual(try spec(["Сезон 1", "Серия 2"]).voice(in: catalog)?.title, "Дубляж (РенТВ)")
        XCTAssertThrowsError(try spec(["Сезон 1", "Серия 2"], voice: "Нет такой").voice(in: catalog))
        XCTAssertThrowsError(try spec(["Сезон 42", "Серия 1"]).voice(in: catalog))
    }

    func testClosestQualityPrefersLower() {
        let source = PlaybackSource(qualities: [1080, 720, 360].map {
            VideoQuality(url: URL(string: "https://cdn.example/\($0).m3u8")!, width: 0, height: $0, bandwidth: 0)
        }, duration: nil, referer: page)
        XCTAssertEqual(source.quality(closestTo: 720)?.height, 720)
        XCTAssertEqual(source.quality(closestTo: 480)?.height, 360)
        XCTAssertEqual(source.quality(closestTo: 240)?.height, 360)
        XCTAssertEqual(source.quality(closestTo: 2160)?.height, 1080)
    }

    func testSubtitleTracksAndVTTConversion() {
        let embed = URL(string: "https://cinemar.cc/embed/117628/x")!
        let tracks = Subtitles.tracks("[Русский]/static/subtitle/1/rus.vtt,[Українська]/static/subtitle/1/ukr.vtt,[Forced, EN]/s/forced-en.vtt", relativeTo: embed)
        XCTAssertEqual(tracks.map(\.label), ["Русский", "Українська", "Forced, EN"])
        XCTAssertEqual(tracks[0].url.absoluteString, "https://cinemar.cc/static/subtitle/1/rus.vtt")
        XCTAssertEqual(tracks.map(\.code), ["rus", "ukr", "Forced, EN"])
        XCTAssertTrue(Subtitles.tracks("", relativeTo: embed).isEmpty)

        let vtt = "\u{FEFF}WEBVTT\r\n\r\nNOTE generated\r\n\r\n00:18.291 --> 00:21.500 align:start\r\n<v Man>[mysterious</v> <i>music</i>]\r\n\r\ncue-2\r\n01:00:44.833 --> 01:00:45.9\r\nNeil &amp; Co\r\nline two\r\n\r\n00:50.000 --> 00:51.000\r\n\r\n"
        XCTAssertEqual(Subtitles.srt(fromVTT: vtt), """
        1
        00:00:18,291 --> 00:00:21,500
        [mysterious <i>music</i>]

        2
        01:00:44,833 --> 01:00:45,900
        Neil & Co
        line two

        """)
    }

    func testSearchResultsFromCurrentAndClassicLayouts() throws {
        let base = URL(string: "https://lv.hdrezka.inc/search/?q=x")!
        let results = SiteSearch.results(html: try text("search-page.html"), url: base)
        XCTAssertEqual(results.count, 3)
        XCTAssertEqual(results[0].title, "Игра престолов")
        XCTAssertEqual(results[0].url.absoluteString, "https://lv.hdrezka.inc/serialy/4325-igra-prestolov.html")
        XCTAssertEqual(results[0].kind, "Сериал")
        XCTAssertEqual(results[0].episodes, "1-8 сезон 1-7 серия")
        XCTAssertTrue(results[0].info.hasPrefix("2011"))
        XCTAssertEqual(results[0].posterURL?.host, "lv.hdrezka.inc")
        XCTAssertEqual(results[1].kind, "Фильм")

        let classic = """
        <div class="b-content__inline_item" data-id="1" data-url="https://rezka.example/films/1-a.html">
        <div class="b-content__inline_item-cover"><a href="https://rezka.example/films/1-a.html"><img src="https://img.example/a.jpg" /><span class="info">2 сезон</span><i class="entity">Сериал</i></a></div>
        <div class="b-content__inline_item-link"><a href="https://rezka.example/films/1-a.html">Фильм &amp; Ко</a> <div>2020, США, Драма</div></div></div>
        """
        let parsed = SiteSearch.results(html: classic, url: base)
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed[0].title, "Фильм & Ко")
        XCTAssertEqual(parsed[0].info, "2020, США, Драма")
        XCTAssertEqual(parsed[0].episodes, "2 сезон")
        XCTAssertEqual(parsed[0].posterURL?.absoluteString, "https://img.example/a.jpg")
        XCTAssertEqual(try SiteSearch.url(query: "игра престолов", site: URL(string: "https://lv.hdrezka.inc/filmy/1.html")!).absoluteString,
                       "https://lv.hdrezka.inc/search/?do=search&subaction=search&q=%D0%B8%D0%B3%D1%80%D0%B0%20%D0%BF%D1%80%D0%B5%D1%81%D1%82%D0%BE%D0%BB%D0%BE%D0%B2")
    }

    func testTransferMeterSpeedAndRemainingTime() {
        var meter = TransferMeter(window: 10)
        XCTAssertNil(meter.speed)
        meter.add(bytes: 1_000, at: 0)
        meter.add(bytes: 3_000, at: 1)
        meter.add(bytes: 11_000, at: 5)
        XCTAssertEqual(meter.speed ?? 0, 2_000, accuracy: 0.01)
        XCTAssertEqual(meter.remainingSeconds(total: 21_000, done: 11_000) ?? 0, 5, accuracy: 0.01)
        meter.add(bytes: 31_000, at: 20)
        XCTAssertEqual(meter.speed ?? 0, 20_000 / 15, accuracy: 0.01)
        let progress = DownloadProgress(segmentsDone: 1, segmentCount: 4, bytesDone: 100, durationDone: 6, totalDuration: 24,
                                        resume: ResumeState(fingerprint: "", segmentsDone: 1, bytesDone: 100))
        XCTAssertEqual(progress.estimatedBytes, 400)
        XCTAssertEqual(progress.fraction, 0.25)
    }

    func testFingerprintIgnoresRefreshedTokens() throws {
        let one = try HLSParser.media("#EXTM3U\n#EXTINF:6,\nhttps://a.example/tok1/seg-1.ts?x=1\n#EXTINF:2,\nhttps://a.example/tok1/seg-2.ts\n#EXT-X-ENDLIST", url: page)
        let two = try HLSParser.media("#EXTM3U\n#EXTINF:6,\nhttps://b.example/tok2/seg-1.ts?x=2\n#EXTINF:2,\nhttps://b.example/tok2/seg-2.ts\n#EXT-X-ENDLIST", url: page)
        let other = try HLSParser.media("#EXTM3U\n#EXTINF:6,\nhttps://a.example/tok1/seg-1.ts\n#EXTINF:3,\nhttps://a.example/tok1/seg-2.ts\n#EXT-X-ENDLIST", url: page)
        XCTAssertEqual(one.fingerprint, two.fingerprint)
        XCTAssertNotEqual(one.fingerprint, other.fingerprint)
    }

    func testHistoryWithQueueStateRoundTrips() throws {
        let folder = FileManager.default.temporaryDirectory
        var item = DownloadItem(spec: spec(["Сезон 1", "Серия 1"]), directoryURL: folder, position: 3)
        item.resume = ResumeState(fingerprint: "2-abc", segmentsDone: 1, bytesDone: 376)
        item.status = .paused
        item.parallelism = 12
        let decoded = try JSONDecoder().decode([DownloadItem].self, from: JSONEncoder().encode([item]))[0]
        XCTAssertEqual(decoded.spec, item.spec)
        XCTAssertEqual(decoded.resume, item.resume)
        XCTAssertEqual(decoded.status, .paused)
        XCTAssertEqual(decoded.queuePosition, 3)
        XCTAssertEqual(decoded.parallelism, 12)
        XCTAssertEqual(decoded.partialName, ".rezkaload-\(item.id.uuidString).partial")
    }

    func testLegacyHistoryWithoutPerJobLimitDecodes() throws {
        let item = DownloadItem(spec: spec([]), directoryURL: FileManager.default.temporaryDirectory, position: 1)
        let data = try JSONEncoder().encode(item)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "parallelism")
        let decoded = try JSONDecoder().decode(DownloadItem.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(decoded.parallelism)
        XCTAssertEqual(decoded.id, item.id)
    }

    func testRemuxTransportStreamToPlayableMP4() async throws {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: output) }
        try await MP4Remuxer.remux(fixture("sample.ts"), to: output)
        let asset = AVURLAsset(url: output)
        let duration = try await asset.load(.duration)
        XCTAssertEqual(duration.seconds, 2, accuracy: 0.1)
        let video = try await asset.loadTracks(withMediaType: .video)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(video.count, 1)
        XCTAssertEqual(audio.count, 1)
        let size = try await video[0].load(.naturalSize)
        XCTAssertEqual(size, CGSize(width: 64, height: 48))
        let formats = try await audio[0].load(.formatDescriptions)
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(try XCTUnwrap(formats.first)), kAudioFormatMPEG4AAC)
        // Every frame is copied, none re-encoded or dropped.
        let reader = try AVAssetReader(asset: asset)
        let output2 = AVAssetReaderTrackOutput(track: video[0], outputSettings: nil)
        reader.add(output2)
        XCTAssertTrue(reader.startReading())
        var frames = 0
        while let buffer = output2.copyNextSampleBuffer() { frames += CMSampleBufferGetNumSamples(buffer) }
        XCTAssertEqual(frames, 48)
    }

    func testRemuxRejectsNonVideoAndKeepsNoOutput() async throws {
        let input = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".ts")
        let output = input.deletingPathExtension().appendingPathExtension("mp4")
        defer { try? FileManager.default.removeItem(at: input) }
        try (Data([0x47, 0x1F, 0xFF, 0x10]) + Data(count: 184)).write(to: input)
        do { try await MP4Remuxer.remux(input, to: output); XCTFail("No video must not produce an MP4") }
        catch { XCTAssertFalse(FileManager.default.fileExists(atPath: output.path)) }
    }
    func testPartFromAPositionGetsItsOwnNameSegmentAndShiftedSubtitles() {
        var episode = spec(["Сезон 1", "Серия 3"])
        episode.startTime = 5098
        XCTAssertEqual(episode.outputLocation.name, "S01E03 — с 1.24.58")
        episode.seriesFolders = false
        XCTAssertEqual(episode.outputLocation.name, episode.displayName + " — с 1.24.58")

        let url = URL(string: "https://cdn.example/s.ts")!
        let playlist = MediaPlaylist(segments: [6, 6, 4].map { MediaSegment(url: url, duration: $0) })
        XCTAssertEqual(playlist.segment(at: 0).index, 0)
        XCTAssertEqual(playlist.segment(at: 7).index, 1)
        XCTAssertEqual(playlist.segment(at: 7).start, 6)
        XCTAssertEqual(playlist.segment(at: 12).index, 2)
        XCTAssertEqual(playlist.segment(at: 99).index, 2)
        XCTAssertEqual(playlist.segment(at: 99).start, 12)

        let vtt = "WEBVTT\n\n00:05.000 --> 00:08.000\nbefore\n\n00:09.500 --> 00:11.000\nacross\n\n01:00:10.250 --> 01:00:12.000\nlater\n"
        XCTAssertEqual(Subtitles.srt(fromVTT: vtt, shift: 10), """
        1
        00:00:00,000 --> 00:00:01,000
        across

        2
        01:00:00,250 --> 01:00:02,000
        later

        """)
    }

    func testPosterStoreKeepsOnlyImagesUnderStableNames() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = PosterStore(directory: folder)
        let link = URL(string: "https://static.example/i/2026/poster.jpg")!
        XCTAssertEqual(store.file(for: link), store.file(for: link))
        XCTAssertNotEqual(store.file(for: link), store.file(for: URL(string: "https://static.example/i/2026/other.jpg")!))
        let samples: [(Data, Bool)] = [
            (Data([0xFF, 0xD8, 0xFF, 0xE0, 0, 0]), true),
            (Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A]), true),
            (Data("RIFF\u{0}\u{0}\u{0}\u{0}WEBPVP8 ".utf8), true),
            (Data("<!DOCTYPE html><html>".utf8), false),
            (Data([0x47, 0x40]), false),
        ]
        for (index, (bytes, expected)) in samples.enumerated() {
            let file = folder.appendingPathComponent("\(index)")
            try bytes.write(to: file)
            XCTAssertEqual(PosterStore.isImage(file), expected, "sample \(index)")
        }
        // Records saved before covers were kept still decode.
        let old = #"{"pageURL":"https://lv.hdrezka.inc/filmy/1.html","title":"T","year":"","folderTitles":[],"qualityHeight":720,"format":"mp4","subtitles":true,"seriesFolders":true}"#
        XCTAssertNil(try JSONDecoder().decode(DownloadSpec.self, from: Data(old.utf8)).posterURL)
    }
}
