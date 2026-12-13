import AppKit
import AVFoundation
import Foundation

/// Runs the real PlayerViewModel and CinemarProvider. Only provider HTTP is
/// stubbed; AVPlayer loads real seekable HLS media from an isolated local server.
@main
struct PlayerStateHarness {
    struct Failure: Error { let message: String }

    @MainActor static func main() async {
        do {
            let server = URL(string: CommandLine.arguments[1])!
            try await testRoomStartup(server)
            try await testHistoryRefresh(server)
            try await testAutomaticRecovery(server)
            try await testFailureDuringPlayback(server)
            try await testBoundedRecoveryAndRetry(server)
            try await testPageFailureAndMissingVoice(server)
            try await testSwitchAndCloseCancelRefresh(server)
            try await testStandaloneRetry(server)
            try await testLocalRetry(server)
            try await testStandaloneLocalFiles(server, fixture: URL(fileURLWithPath: CommandLine.arguments[2]))
            try await testSubtitles(server, fixture: URL(fileURLWithPath: CommandLine.arguments[2]))
            print("PLAYER STATE: 8 recovery/lifecycle, 5 standalone local-file and 6 subtitle checks passed")
            fflush(stdout)
            exit(0)
        } catch {
            print("FAIL: \(error)")
            fflush(stdout)
            exit(1)
        }
    }

    @MainActor static func testStandaloneLocalFiles(_ server: URL, fixture: URL) async throws {
        let env = try Environment(server)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Rezkaload-Local-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("My Video.mp4")
        let missing = folder.appendingPathComponent("Missing.mp4")
        let corrupt = folder.appendingPathComponent("Corrupt.mp4")
        try FileManager.default.copyItem(at: fixture, to: file)
        try Data("not a video".utf8).write(to: corrupt)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let history = try encoder.encode(env.downloads.downloadHistory)
        defer {
            env.cleanup()
            for url in [file, missing, corrupt] { StreamResumeStore.clear(for: "file:" + url.standardizedFileURL.path) }
            try? FileManager.default.removeItem(at: folder)
        }
        env.player.openLocal(file)
        try await wait("standalone local video loads") { env.player.player.currentItem?.status == .readyToPlay }
        try require(env.player.title == "My Video", "Filename becomes player title")
        try require(!env.player.isStreaming && env.player.activeItemID == nil, "Local video is not streaming or a download")
        try require(!env.player.player.automaticallyWaitsToMinimizeStalling, "Local playback does not wait for buffering")
        let seeked = await env.player.player.seek(to: CMTime(seconds: 25, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        try require(seeked, "Local seek succeeds")
        env.player.windowClosed()
        try require(env.player.hasVideo, "Closing standalone file keeps its paused asset for reopening")
        try require((StreamResumeStore.position(for: "file:" + file.standardizedFileURL.path, duration: 90) ?? 0) >= 24, "Window close saves file position")
        let reopened = PlayerViewModel(downloadVM: env.downloads)
        reopened.openLocal(file)
        try await wait("new player resumes standalone file") { reopened.player.currentItem?.status == .readyToPlay && reopened.player.currentTime().seconds >= 24 }
        reopened.windowClosed()
        env.player.openLocal(file)
        try await wait("same player reopens closed local file") { env.player.player.currentItem?.status == .readyToPlay && env.player.player.currentTime().seconds >= 24 }
        _ = NSApplication.shared
        env.player.enterFloating()
        try require(env.player.isFloating, "Local file enters the real floating player")
        env.player.returnFromFloating()
        try require(!env.player.isFloating && env.player.hasVideo, "Returning from floating keeps the local asset")
        env.player.windowClosed()
        try require(env.player.hasVideo, "Closing after PiP preserves paused local playback")
        print("PASS: standalone file ready, filename, instant playback, close/new-player/same-player resume and PiP return")

        env.player.openLocal(missing)
        try require(env.player.playbackError?.contains("Файл недоступен") == true, "Missing file has clear inline error")
        try require(env.player.player.currentItem == nil && !env.player.isRefreshingSource, "Missing file never refreshes online")
        try FileManager.default.copyItem(at: fixture, to: missing)
        env.player.retry()
        try await wait("missing file becomes available and retries") { env.player.player.currentItem?.status == .readyToPlay }
        print("PASS: missing local file error and retry after file restoration")

        env.player.openLocal(corrupt)
        try await wait("corrupt local file reports failure") { env.player.playbackError != nil }
        try require(!env.player.isRefreshingSource && env.player.activeItemID == nil, "Corrupt file never enters online recovery")
        env.player.retry()
        try await wait("corrupt retry remains bounded") { env.player.playbackError != nil }
        print("PASS: corrupt file and retry show errors without network recovery")

        FixtureProtocol.mode = .slow
        env.player.streamItem(env.record)
        env.player.openLocal(file)
        try await wait("local file replaces pending online resolution") { env.player.player.currentItem?.status == .readyToPlay }
        try await Task.sleep(for: .milliseconds(700))
        try require(env.player.stream?.url == file && !env.player.isRefreshingSource, "Late network response cannot replace local video")
        env.player.player.pause()
        _ = await env.player.player.seek(to: CMTime(seconds: 88, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        let media = env.player.player.currentItem!
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: media)
        try await Task.sleep(for: .milliseconds(50))
        env.player.windowClosed()
        try require(StreamResumeStore.position(for: "file:" + file.standardizedFileURL.path, duration: 90) == nil, "Completion bookmark stays cleared after close")
        _ = await env.player.player.seek(to: CMTime(seconds: 25, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        env.player.windowClosed()
        try require((StreamResumeStore.position(for: "file:" + file.standardizedFileURL.path, duration: 90) ?? 0) >= 24, "Seeking back after completion saves a new bookmark")
        print("PASS: local switch cancels pending online source, completion clears bookmark, rewatch saves again")
        let finalHistory = try encoder.encode(env.downloads.downloadHistory)
        try require(finalHistory == history, "Standalone playback never changes download history")
        print("PASS: standalone playback leaves download history untouched")
    }

    @MainActor static func testSubtitles(_ server: URL, fixture: URL) async throws {
        let env = try Environment(server)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Rezkaload-Subs-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let first = folder.appendingPathComponent("First.mp4"), second = folder.appendingPathComponent("Second.mp4")
        for file in [first, second] { try FileManager.default.copyItem(at: fixture, to: file) }
        func write(_ name: String, _ line: String) throws {
            try Data("1\n00:00:10,000 --> 00:00:20,000\n\(line)\n".utf8).write(to: folder.appendingPathComponent(name))
        }
        try write(".First.rus.srt", "Первый")
        try write(".First.eng.srt", "First")
        defer {
            env.cleanup()
            for url in [first, second] { StreamResumeStore.clear(for: "file:" + url.standardizedFileURL.path) }
            try? FileManager.default.removeItem(at: folder)
        }
        let subs = env.player.subtitles
        func seek(_ seconds: Double) async {
            env.player.player.pause()
            _ = await env.player.player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        func option(_ code: String) -> String? { subs.options.first { $0.code == code }?.id }

        env.player.openLocal(first)
        try await wait("sidecars found") { subs.options.count == 2 && env.player.player.currentItem?.status == .readyToPlay }
        subs.select(option("rus"))
        await seek(12)
        try await wait("paused seek shows the line") { subs.text == "Первый" }
        await seek(30)
        try await wait("paused seek hides the line") { subs.text == nil }
        await seek(12)
        subs.select(option("eng"))
        try await wait("language switches") { subs.text == "First" }
        subs.select(option("rus"))
        print("PASS: sidecars found, line follows paused seeks, language switches in place")

        env.player.openLocal(first)
        try require(subs.options.count == 2 && subs.selectedID == option("rus"), "Reopening the same video keeps its subtitles")
        env.player.openLocal(second)
        try require(subs.text == nil && subs.options.isEmpty, "Another video starts without the previous subtitles")
        try await Task.sleep(for: .milliseconds(300))
        try require(subs.options.isEmpty && subs.selectedID == nil, "Nothing leaks from the previous video")
        try write(".Second.rus.srt", "Второй")
        subs.refreshSidecars()
        try await wait("files saved after opening are picked up") { subs.options.count == 1 && subs.selectedID != nil }
        try await wait("second ready") { env.player.player.currentItem?.status == .readyToPlay }
        await seek(12)
        try await wait("late sidecar shows") { subs.text == "Второй" }
        print("PASS: reopening keeps, switching clears, late files appear")

        let own = folder.appendingPathComponent("own.srt")
        try "1\n00:00:10,000 --> 00:00:20,000\nСвой\n".data(using: .windowsCP1251)!.write(to: own)
        subs.add(file: own)
        try await wait("own file in the old encoding") { subs.text == "Свой" }
        subs.refreshSidecars()
        try await Task.sleep(for: .milliseconds(200))
        try require(subs.text == "Свой", "A refresh keeps the user's own file")
        print("PASS: own subtitle file, windows-1251")

        func track(_ code: String) -> SubtitleTrack { SubtitleTrack(label: code, url: URL(string: "https://cinemar.cc/subs/\(code).vtt")!) }
        let stream = StreamItem(id: "subs-\(UUID())", title: "Stream", url: server.appendingPathComponent("video.m3u8"),
                                referer: URL(string: "https://cinemar.cc/embed/x"), duration: 90, subtitles: ["eng", "rus"].map(track))
        env.player.stream(stream)
        try await wait("stream ready") { env.player.player.currentItem?.status == .readyToPlay && !subs.isLoading }
        // Awaiting a seek on HLS can stay pending; the line is what matters.
        env.player.player.seek(to: CMTime(seconds: 12, preferredTimescale: 600), completionHandler: { _ in })
        try await wait("remembered language on a stream") { subs.text == "Поток" }
        print("PASS: stream tracks use the remembered language")

        subs.select(nil)
        try require(subs.text == nil, "Off hides the line at once")
        env.player.openLocal(first)
        try await wait("first again") { subs.options.count == 2 }
        try require(subs.selectedID == nil, "Off is remembered for the next video")
        let restarted = SubtitleController(player: AVPlayer(), http: HTTPClient(), defaults: env.defaults, systemLanguages: ["ru"])
        restarted.showSidecars(of: first, key: "x")
        try await wait("restarted") { restarted.options.count == 2 }
        try require(restarted.selectedID == nil, "Off survives a restart")
        subs.select(option("rus"))
        print("PASS: off is remembered")

        let broken = StreamItem(id: "broken-\(UUID())", title: "Broken", url: server.appendingPathComponent("video.m3u8"),
                                duration: 90, subtitles: [track("missing")])
        env.player.stream(broken)
        try await wait("failed track is reported") { subs.failed }
        try await wait("video still plays") { env.player.player.currentItem?.status == .readyToPlay }
        try require(env.player.playbackError == nil && subs.selectedID == nil, "A failed track never breaks the video")
        env.player.openLocal(first)
        try await wait("language kept after a failure") { subs.selectedID == option("rus") && !subs.failed && subs.options.count == 2 }
        StreamResumeStore.clear(for: stream.id)
        StreamResumeStore.clear(for: broken.id)
        print("PASS: failed track leaves the video and the remembered language alone")
        fflush(stdout)
    }

    static func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw Failure(message: message) }
    }

    @MainActor static func wait(_ message: String, until condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Failure(message: "Timed out: \(message)")
    }

    @MainActor final class Environment {
        let suite = "Rezkaload-PlayerTests-\(UUID())"
        let defaults: UserDefaults
        let downloads: DownloadViewModel
        let player: PlayerViewModel
        let record: DownloadItem
        let server: URL

        init(_ server: URL) throws {
            self.server = server
            FixtureProtocol.reset(server: server)
            defaults = UserDefaults(suiteName: suite)!
            let spec = DownloadSpec(pageURL: URL(string: "https://fixture.invalid/movie.html")!, title: "Fixture", year: "2026",
                                    folderTitles: ["Сезон 2", "Серия 3"], voiceTitle: "Dub", qualityHeight: 1080)
            var record = DownloadItem(streamSpec: spec, streamURL: server.appendingPathComponent("expired.m3u8"),
                                      referer: URL(string: "https://cinemar.cc/old"), directoryURL: nil)
            record.playbackDuration = 90
            record.playbackPosition = 20
            self.record = record
            defaults.set(try JSONEncoder().encode([record]), forKey: "downloadHistory")
            downloads = DownloadViewModel(defaults: defaults, automaticallyStart: false)
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [FixtureProtocol.self]
            player = PlayerViewModel(downloadVM: downloads, http: HTTPClient(session: URLSession(configuration: configuration)), defaults: defaults)
        }

        func cleanup() {
            player.windowClosed()
            player.player.replaceCurrentItem(with: nil)
            if let stream = player.stream { StreamResumeStore.clear(for: stream.id) }
            StreamResumeStore.clear(for: "card-\(record.id)")
            defaults.removePersistentDomain(forName: suite)
        }

        var cardStream: StreamItem {
            StreamItem(id: "card-\(record.id)", title: record.movieName,
                       url: server.appendingPathComponent("expired.m3u8"), duration: 90, qualityHeight: 1080)
        }
    }

    @MainActor static func testRoomStartup(_ server: URL) async throws {
        let env = try Environment(server)
        defer { env.cleanup() }
        let descriptor = WatchMedia(kind: "local", title: "Room video", duration: 90, fingerprint: "fixture")
        env.player.setWatchManaged(true)
        env.player.beginWatchOpening(descriptor, position: 42, checking: false)
        try require(env.player.startupPosition == 42 && env.player.duration == 90, "Room target and known duration appear before item")
        env.player.updateRoomStartupPosition(44)
        try require(env.player.startupPosition == 44, "Room target remains current during resolution")
        try require(env.player.startupCaption == "Позиция комнаты · 00:44", "Room caption takes priority over bookmark")
        let source = StreamItem(id: "room-test", title: descriptor.title, url: server.appendingPathComponent("video.m3u8"), duration: 90)
        env.player.stream(source, downloadItemID: env.record.id, watchTogether: true, forRoom: true)
        try require(env.player.startupPosition == 44, "The room takes priority over the 20s bookmark")
        try await wait("HLS positioned at room time before playback") {
            let av = env.player.player
            return av.currentItem?.status == .readyToPlay && abs(av.currentTime().seconds - 44) < 0.2
                && (av.currentItem?.loadedTimeRanges.contains { CMTimeRangeContainsTime($0.timeRangeValue, time: av.currentTime()) } ?? false)
        }
        try require(env.player.player.rate == 0, "Preparation cannot start a paused room")
        env.player.displayedFirstFrame()
        try require(env.player.startupStage == nil, "A frame at the target clears the loading indicator")
        env.player.showWatchSourceFailure()
        env.player.displayedFirstFrame()
        try require(env.player.playbackError != nil, "First frame cannot dismiss a source error")

        // The room is far into that film; then this Mac opens another film to show it.
        env.player.updateRoomStartupPosition(2253.788)
        let fresh = StreamItem(id: "fresh-" + UUID().uuidString, title: "New movie", url: source.url, duration: 90)
        env.player.stream(fresh, watchTogether: true)
        try require((env.player.startupPosition ?? 0) == 0, "A new film must not start at the previous film's room time")
        // Ticks for the previous film keep arriving until the room takes the new one.
        env.player.updateRoomStartupPosition(2254.5)
        try require((env.player.startupPosition ?? 0) == 0, "The previous film's room time is ignored for the new film")
        try await wait("New film ready") { env.player.player.currentItem?.status == .readyToPlay }
        try require(env.player.player.currentTime().seconds < 1, "New film stays at its start")
        try require(env.player.watchStartPosition == 0, "A film without a bookmark is shared from 00:00")
        // Once the room takes it, its time applies again.
        env.player.followRoom()
        env.player.updateRoomStartupPosition(12)
        env.player.retry()
        try require(env.player.startupPosition == 12, "A reload of the room's video starts at the room's time")
    }

    @MainActor static func testHistoryRefresh(_ server: URL) async throws {
        let env = try Environment(server)
        defer { env.cleanup() }
        env.player.streamItem(env.record)
        try require(env.player.startupPosition == 20, "History exposes bookmark before source resolution")
        try require(env.player.startupStage != nil, "History exposes its real loading stage")
        try require(env.downloads.downloadHistory[0].playbackPosition == 20, "Opening preserves bookmark")
        try require(env.player.isRefreshingSource, "History must resolve its durable page, not trust the stored CDN URL")
        try await wait("fresh stream resumes at saved bookmark") {
            env.player.player.currentItem?.status == .readyToPlay && env.player.player.currentTime().seconds >= 19
        }
        try require(FixtureProtocol.pageRequests == 1, "History should resolve HTML once")
        try require(FixtureProtocol.payloads == ["selected-episode-dub"], "Must preserve episode and voice, never use the first catalog entry")
        try require(env.player.stream?.url.path == "/video.m3u8", "Resolved quality URL must replace the expired CDN URL")
        try require(env.player.stream?.qualityHeight == 1080, "Must preserve quality")
        try require(env.downloads.downloadHistory[0].streamURL?.path == "/video.m3u8", "Fresh URL must persist in history")
        try require(env.downloads.downloadHistory[0].streamReferer == URL(string: "https://cinemar.cc/embed/fixture"), "Refresh referer too")
        try require(env.player.playbackError == nil && !env.player.isRefreshingSource, "Recovery state must finish cleanly")
        print("PASS: HTML → embed → selected episode/voice → fresh quality, saved URL/referer, resume at 20s")
        fflush(stdout)
    }

    @MainActor static func testAutomaticRecovery(_ server: URL) async throws {
        let env = try Environment(server)
        defer { env.cleanup() }
        env.player.stream(env.cardStream, downloadItemID: env.record.id)
        let failedMedia = env.player.player.currentItem!
        try await wait("expired card URL auto-recovers") {
            env.player.player.currentItem !== failedMedia && env.player.player.currentItem?.status == .readyToPlay &&
                env.player.player.currentTime().seconds >= 19
        }
        try require(FixtureProtocol.pageRequests == 1, "A failed CDN source should trigger exactly one HTML refresh")
        try require(env.player.stream?.id == env.cardStream.id, "Recovery must preserve the stream bookmark identity")
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: failedMedia)
        try await Task.sleep(for: .milliseconds(100))
        try require(env.downloads.downloadHistory[0].watched != true, "Late end notification from failed source must be ignored")
        print("PASS: AVPlayer failure auto-renews from HTML once, preserves bookmark identity, ignores stale callbacks")
        fflush(stdout)
    }

    @MainActor static func testFailureDuringPlayback(_ server: URL) async throws {
        let env = try Environment(server)
        defer { env.cleanup() }
        env.player.streamItem(env.record)
        try await wait("playback before midstream error") {
            env.player.player.currentItem?.status == .readyToPlay && env.player.player.currentTime().seconds >= 19
        }
        let oldMedia = env.player.player.currentItem!
        env.player.player.seek(to: CMTime(seconds: 35, preferredTimescale: 600), completionHandler: { _ in })
        try await wait("seek to 35s") { env.player.player.currentTime().seconds >= 34 }
        NotificationCenter.default.post(name: .AVPlayerItemFailedToPlayToEndTime, object: oldMedia,
                                        userInfo: [AVPlayerItemFailedToPlayToEndTimeErrorKey: URLError(.resourceUnavailable)])
        try await wait("midstream failure recovers at current position") {
            env.player.player.currentItem !== oldMedia && env.player.player.currentItem?.status == .readyToPlay &&
                env.player.player.currentTime().seconds >= 34
        }
        try require(FixtureProtocol.pageRequests == 2, "Midstream error must fetch a new source from HTML")
        try require(env.player.playbackError == nil, "Recovered stream should clear the error")
        print("PASS: failure during playback renews HTML and resumes at current 35s position")
        fflush(stdout)
    }

    @MainActor static func testBoundedRecoveryAndRetry(_ server: URL) async throws {
        let env = try Environment(server)
        defer { env.cleanup() }
        FixtureProtocol.mode = .unplayable
        env.player.stream(env.cardStream, downloadItemID: env.record.id)
        try await wait("renewed but unavailable stream reports error") { env.player.playbackError != nil }
        try require(FixtureProtocol.pageRequests == 1, "Recovery must not loop indefinitely")
        try await Task.sleep(for: .milliseconds(500))
        try require(FixtureProtocol.pageRequests == 1, "No extra renewal after the refreshed source fails")
        try require(env.downloads.downloadHistory[0].playbackPosition == 20, "Failed seek must not overwrite the saved bookmark")
        let failedMedia = env.player.player.currentItem
        FixtureProtocol.mode = .good
        env.player.retry()
        try await wait("Retry resolves again and replaces failed media") {
            env.player.player.currentItem !== failedMedia && env.player.player.currentItem?.status == .readyToPlay &&
                env.player.player.currentTime().seconds >= 19
        }
        try require(FixtureProtocol.pageRequests == 2, "Retry must reload original page instead of calling play on a failed item")
        print("PASS: bounded automatic recovery, clear terminal error, Retry gets a new source and keeps position")
        fflush(stdout)
    }

    @MainActor static func testPageFailureAndMissingVoice(_ server: URL) async throws {
        let env = try Environment(server)
        defer { env.cleanup() }
        FixtureProtocol.mode = .pageMissing
        env.player.streamItem(env.record)
        try await wait("original page unavailable") { env.player.playbackError != nil }
        try require(!env.player.isRefreshingSource && !env.player.hasVideo, "HTML resolution failure must be shown without an AVPlayerItem")
        FixtureProtocol.mode = .missingVoice
        env.player.retry()
        try await wait("requested voice no longer available") { env.player.playbackError?.contains("Dub") == true }
        try require(FixtureProtocol.payloads.isEmpty, "Must not silently switch voice or episode")
        FixtureProtocol.mode = .good
        env.player.retry()
        try await wait("retry succeeds after page recovers") { env.player.player.currentItem?.status == .readyToPlay }
        print("PASS: missing HTML/voice produces actionable error; Retry recovers without silent voice substitution")
        fflush(stdout)
    }

    @MainActor static func testSwitchAndCloseCancelRefresh(_ server: URL) async throws {
        let env = try Environment(server)
        defer { env.cleanup() }
        FixtureProtocol.mode = .slow
        env.player.streamItem(env.record)
        let standalone = StreamItem(id: UUID().uuidString, title: "Other movie", url: server.appendingPathComponent("video.m3u8"))
        env.player.stream(standalone)
        try await Task.sleep(for: .seconds(1))
        try require(env.player.stream?.id == standalone.id && env.player.activeItemID == nil, "Late HTML response must not replace another movie")
        try require(env.downloads.downloadHistory[0].streamURL == env.record.streamURL, "Cancelled refresh must not update history")
        env.player.streamItem(env.record)
        env.player.windowClosed()
        try await Task.sleep(for: .seconds(1))
        try require(!env.player.isRefreshingSource && env.player.player.rate == 0 && !env.player.hasVideo, "Closing during refresh must not start playback later")
        StreamResumeStore.clear(for: standalone.id)
        print("PASS: switching movie and closing cancel in-flight source refresh and delayed playback")
        fflush(stdout)
    }

    @MainActor static func testStandaloneRetry(_ server: URL) async throws {
        let env = try Environment(server)
        defer { env.cleanup() }
        let standalone = StreamItem(id: UUID().uuidString, title: "Direct URL", url: server.appendingPathComponent("missing.m3u8"))
        env.player.stream(standalone)
        try await wait("standalone failure") { env.player.playbackError != nil }
        let failedMedia = env.player.player.currentItem
        env.player.retry()
        try require(env.player.player.currentItem !== failedMedia, "Standalone Retry must create a new AVPlayerItem even with identical stream ID")
        try require(FixtureProtocol.pageRequests == 0, "A bare stream must not invent an HTML page")
        StreamResumeStore.clear(for: standalone.id)
        print("PASS: standalone Retry rebuilds failed AVPlayerItem without inventing a source page")
        fflush(stdout)
    }

    @MainActor static func testLocalRetry(_ server: URL) async throws {
        let env = try Environment(server)
        defer { env.cleanup() }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("invalid-\(UUID()).mp4")
        try Data([1, 2, 3]).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        var local = env.record
        local.status = .completed
        local.filePath = file
        env.player.open(local)
        try await wait("invalid local media") { env.player.playbackError != nil }
        let failedMedia = env.player.player.currentItem
        env.player.retry()
        try require(env.player.player.currentItem !== failedMedia, "Local Retry must rebuild failed AVPlayerItem")
        try require(FixtureProtocol.pageRequests == 0, "Available local file should not resolve remote HTML")
        print("PASS: local-file Retry rebuilds media without remote requests")
        fflush(stdout)
    }
}

private final class FixtureProtocol: URLProtocol, @unchecked Sendable {
    enum Mode { case good, unplayable, pageMissing, missingVoice, slow }
    private static let lock = NSLock()
    private static var state = (mode: Mode.good, server: URL(string: "http://127.0.0.1")!, requests: 0, payloads: [String]())
    private let stopped = NSLock()
    private var cancelled = false

    static func reset(server: URL) { lock.lock(); defer { lock.unlock() }; state = (.good, server, 0, []) }
    static var mode: Mode {
        get { lock.lock(); defer { lock.unlock() }; return state.mode }
        set { lock.lock(); defer { lock.unlock() }; state.mode = newValue }
    }
    static var pageRequests: Int { lock.lock(); defer { lock.unlock() }; return state.requests }
    static var payloads: [String] { lock.lock(); defer { lock.unlock() }; return state.payloads }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let snapshot = Self.state
        let url = request.url!
        if url.path == "/movie.html" { Self.state.requests += 1 }
        if url.path == "/api/playlist/load", let body = requestBody(),
           let payload = try? JSONDecoder().decode(String.self, from: body) { Self.state.payloads.append(payload) }
        Self.lock.unlock()
        let serve = { [self] in
            self.stopped.lock()
            defer { self.stopped.unlock() }
            guard !self.cancelled else { return }
            var code = 200
            let text: String
            switch url.path {
            case "/movie.html":
                code = snapshot.mode == .pageMissing ? 404 : 200
                text = "<h1>Fixture</h1><iframe src=\"https://cinemar.cc/embed/fixture\"></iframe>"
            case "/embed/fixture":
                let selectedVoice = snapshot.mode == .missingVoice ? "Unavailable dub" : "Dub"
                let voices: [[String: String]] = [["id": "other", "title": "Other voice", "data": "wrong-voice"],
                                                 ["id": "selected", "title": selectedVoice, "data": "selected-episode-dub"]]
                let nodes: [[String: Any]] = [["id": "season", "title": "Сезон 2", "folder": [
                    ["id": "wrong-episode", "title": "Серия 2", "folder": [["id": "dub", "title": "Dub", "data": "wrong-episode"]]],
                    ["id": "episode", "title": "Серия 3", "folder": voices]]]]
                let configuration = try! JSONSerialization.data(withJSONObject: ["file": nodes])
                text = "<script>Cinemar(\(String(decoding: configuration, as: UTF8.self)))</script>"
            case "/api/playlist/load":
                let response: [String: Any] = ["file": "https://cinemar.cc/master.m3u8", "duration": 90]
                text = String(decoding: try! JSONSerialization.data(withJSONObject: response), as: UTF8.self)
            case "/master.m3u8":
                let selected = snapshot.mode == .unplayable ? "missing.m3u8" : "video.m3u8"
                text = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=20000,RESOLUTION=1280x720\n\(snapshot.server)/wrong-quality.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=40000,RESOLUTION=1920x1080\n\(snapshot.server)/\(selected)\n"
            case "/subs/rus.vtt": text = "WEBVTT\n\n00:00:10.000 --> 00:00:20.000\nПоток\n"
            case "/subs/eng.vtt": text = "WEBVTT\n\n00:00:10.000 --> 00:00:20.000\nStream\n"
            default:
                code = 404
                text = "Not found"
            }
            self.client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: Data(text.utf8))
            self.client?.urlProtocolDidFinishLoading(self)
        }
        if snapshot.mode == .slow { DispatchQueue.global().asyncAfter(deadline: .now() + 0.5, execute: serve) }
        else { serve() }
    }

    private func requestBody() -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }

    override func stopLoading() { stopped.lock(); cancelled = true; stopped.unlock() }
}
