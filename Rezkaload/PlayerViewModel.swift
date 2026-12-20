import AppKit
import UniformTypeIdentifiers
import AVFoundation
import Combine
import Foundation

/// One player window over the downloads history: continues from the saved
/// bookmark, saves the position while watching, streams live HLS media
/// directly without downloading, and moves the video into the floating mini player.
@MainActor
final class PlayerViewModel: ObservableObject {
    @Published private(set) var item: DownloadItem?
    @Published private(set) var stream: StreamItem?
    @Published private(set) var duration: Double?
    @Published private(set) var isFloating = false
    @Published private(set) var playbackError: String?
    @Published private(set) var activeItemID: UUID?
    @Published private(set) var isRefreshingSource = false
    @Published private(set) var watchManaged = false
    private(set) var isWindowOpen = false
    /// Room transport is explicit; AVKit rate changes are not user-intent signals.
    var onSoloPlayback: (() -> Void)?
    var watchControl: ((String, Double?) -> Void)?
    /// The shared video's window closed (true) or opened again (false): stepping away from the room.
    var watchAway: ((Bool) -> Void)?
    /// The room may consume the first failure of a hinted source to resolve its card once.
    var watchSourceFailed: (() -> Bool)?

    /// Brings the player window to the front; the window sets it when it appears.
    var showWindow: (() -> Void)?

    let player = RoomAwarePlayer()
    let subtitles: SubtitleController

    private let downloadVM: DownloadViewModel
    private let provider: CinemarProvider
    private var openTiming: PlaybackOpenTiming?
    private var firstPlaybackObservation: AnyCancellable?
    private var timeObserver: Any?
    private var endObservation: AnyCancellable?
    private var statusObservation: AnyCancellable?
    private var failureObservation: AnyCancellable?
    private var downloadObservation: AnyCancellable?
    private var sourceTask: Task<Void, Never>?
    // AVAssetResourceLoader's delegate is weak; retain the active master for playback.
    private var splitAudioLoader: SplitAudioResourceLoader?
    private var playbackID = UUID()
    private var sourceRecovery = PlaybackSourceRecovery()
    @Published private(set) var startupPosition: Double?
    @Published private(set) var startupStage: String?
    private var startupTitle: String?
    private var roomStartupPosition: Double?
    /// The player shows, or is opening, the room's own video, so the room's time is where it
    /// starts. A film opened here for the room is not the room's video until the room takes it:
    /// until then it starts from its own bookmark, never from the previous film's room time.
    private var followsRoom = false
    private var startupSeekInFlight = false
    @Published private var pendingResume: Double?

    var startupCaption: String? {
        guard let position = startupPosition, position > 0 else { return nil }
        return (watchManaged ? "Позиция комнаты · " : "Продолжение с ") + PlaybackResume.clock(position)
    }

    func updateRoomStartupPosition(_ position: Double) {
        guard position.isFinite, followsRoom else { return }
        roomStartupPosition = max(0, position)
        if startupStage != nil { startupPosition = roomStartupPosition }
    }

    func beginWatchOpening(_ descriptor: WatchMedia, position: Double, checking: Bool) {
        persist()
        beginPlaybackRequest()
        player.remotePause()
        player.replaceCurrentItem(with: nil)
        activeItemID = nil; item = nil; stream = nil
        startupTitle = descriptor.title
        followsRoom = true
        roomStartupPosition = max(0, position)
        startupPosition = roomStartupPosition
        duration = descriptor.duration ?? descriptor.stream?.duration
        startupStage = checking ? "Проверяем ссылку…" : "Ищем видео…"
        if !checking, descriptor.stream != nil { startupStage = "Обновляем ссылку…" }
        isRefreshingSource = true
    }

    /// The room took the video on screen (shared from here, or already open when it arrived).
    func followRoom() { followsRoom = true }

    private func leaveRoomTimeline() { followsRoom = false; roomStartupPosition = nil }

    func updatingWatchLink() {
        if watchManaged, isRefreshingSource { startupStage = "Обновляем ссылку…" }
    }

    func displayedFirstFrame() {
        guard startupStage != nil, player.currentItem != nil, pendingResume == nil, playbackError == nil else { return }
        if watchManaged, let target = startupPosition, abs(player.currentTime().seconds - target) > 1 { return }
        startupStage = nil
        startupPosition = nil
    }

    // Security scopes stay open for the session: reopening an already loaded
    // video must keep working after its window was closed.
    private var scopes: Set<URL> = []
    private var localScope: URL?
    private var localVideoPanel: NSOpenPanel?
    private var lastLocalDirectory: URL?
    private var finishedCurrent = false
    /// Where a local file begins in the whole video: bookmarks stay on the
    /// video's timeline, so a part downloaded from 1:24:50 shares them with streaming.
    private var fileStart: Double = 0
    private lazy var floating = FloatingPlayerController(
        player: player,
        subtitles: subtitles,
        onReturn: { [weak self] in self?.returnFromFloating() },
        onClose: { [weak self] in self?.closeFloating() },
        onTransport: { [weak self] action, value in
            guard let self, self.watchManaged else { return false }
            self.watchControl?(action, value)
            return true
        }
    )

    init(downloadVM: DownloadViewModel, http: HTTPClient = HTTPClient(), defaults: UserDefaults = .standard) {
        self.downloadVM = downloadVM
        provider = CinemarProvider(http: http)
        subtitles = SubtitleController(player: player, http: http, defaults: defaults)
        // Local files start instantly, so a resume does not wait for buffering.
        player.automaticallyWaitsToMinimizeStalling = false
        player.actionAtItemEnd = .pause
        firstPlaybackObservation = player.publisher(for: \.timeControlStatus)
            .sink { [weak self] _ in Task { @MainActor in self?.logFirstPlayback() } }
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 5, preferredTimescale: 600), queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated { self?.persist(position: time.seconds) }
        }
        // A video can be opened before its subtitle files are saved.
        downloadObservation = downloadVM.$downloadHistory
            .map { [weak self] history in
                history.first { $0.id == self?.item?.id && $0.status == .completed }?.id
            }
            .removeDuplicates()
            .sink { [weak self] id in if id != nil { self?.subtitles.refreshSidecars() } }
    }

    deinit {
        sourceTask?.cancel()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        localScope?.stopAccessingSecurityScopedResource()
        for scope in scopes { scope.stopAccessingSecurityScopedResource() }
    }

    var title: String { stream?.title ?? item?.movieName ?? startupTitle ?? "Плеер" }
    var hasVideo: Bool { player.currentItem != nil }
    var isStreaming: Bool { stream.map { !$0.url.isFileURL } ?? false }

    var watchSpec: DownloadSpec? {
        guard let activeItemID else { return nil }
        return downloadVM.downloadHistory.first { $0.id == activeItemID }?.spec
    }

    @discardableResult
    func recordWatchMedia(_ descriptor: WatchMedia) -> DownloadItem? { downloadVM.recordWatchMedia(descriptor) }

    var watchStreamHint: WatchStreamHint? {
        // The existing wire hint carries only one playlist. Share the durable card
        // instead, so each viewer resolves the selected voice as well as the video.
        if stream?.audioURL != nil { return nil }
        if let stream, ["http", "https"].contains(stream.url.scheme?.lowercased() ?? "") {
            let tracks = stream.subtitles.prefix(8).map { WatchStreamHint.Subtitle(label: $0.label, url: $0.url.absoluteString) }
            let hint = WatchStreamHint(url: stream.url.absoluteString, referer: stream.referer?.absoluteString,
                                       duration: stream.duration.flatMap { $0.isFinite && $0 > 0 && $0 <= 604800 ? $0 : nil },
                                       subtitles: tracks.isEmpty ? nil : tracks)
            if (try? hint.validate()) != nil { return hint }
        }
        if let activeItemID, let record = downloadVM.downloadHistory.first(where: { $0.id == activeItemID }),
           record.streamAudioURL == nil, let url = record.streamURL {
            let hint = WatchStreamHint(url: url.absoluteString, referer: record.streamReferer?.absoluteString)
            if (try? hint.validate()) != nil { return hint }
        }
        return nil
    }

    func openWatchHint(_ descriptor: WatchMedia) throws {
        guard let hint = descriptor.stream, let url = URL(string: hint.url) else { throw WatchFailure("Нет ссылки на видео.") }
        try hint.validate()
        let record = recordWatchMedia(descriptor)
        stream(StreamItem(id: "watch:" + UUID().uuidString, title: descriptor.title, url: url,
                          referer: hint.referer.flatMap(URL.init(string:)), duration: hint.duration,
                          qualityHeight: descriptor.qualityHeight,
                          subtitles: (hint.subtitles ?? []).compactMap { track in
                              URL(string: track.url).map { SubtitleTrack(label: track.label, url: $0) }
                          }), downloadItemID: record?.id, watchTogether: true, forRoom: true)
    }

    /// Where a shared video starts for everyone: the current spot when this video is already
    /// playing here, otherwise its bookmark — on the whole-video timeline, like the stream.
    var watchStartPosition: Double {
        let current = player.currentTime().seconds
        if player.currentItem != nil, current.isFinite, current > PlaybackResume.startThreshold { return current + fileStart }
        if isRefreshingSource, let pendingResume { return pendingResume }
        if let activeItemID, let record = downloadVM.downloadHistory.first(where: { $0.id == activeItemID }),
           let saved = PlaybackResume.position(saved: record.playbackPosition, duration: record.playbackDuration) { return saved }
        if let stream, let saved = StreamResumeStore.position(for: stream.id, duration: stream.duration) { return saved }
        return 0
    }

    var localVideoURL: URL? {
        guard let url = (player.currentItem?.asset as? AVURLAsset)?.url, url.isFileURL else { return nil }
        return url
    }

    func setWatchManaged(_ enabled: Bool) {
        guard watchManaged != enabled else { return }
        watchManaged = enabled
        if !enabled { leaveRoomTimeline() }
        player.roomControl = enabled ? { [weak self] action, value in self?.watchControl?(action, value) } : nil
        player.remotePause()
        // The room owns buffering (one chunk ahead) and needs frame-accurate setRate(atHostTime:),
        // which AVFoundation only allows with its own stall-avoidance wait disabled.
        player.automaticallyWaitsToMinimizeStalling = enabled ? false : (stream.map { !$0.url.isFileURL } ?? false)
        // Invalidate old bookmark seeks and source refreshes before the room takes ownership.
        beginPlaybackRequest()
        if let media = player.currentItem {
            media.cancelPendingSeeks()
            observe(media: media)
            loadDuration(media: media, requestID: playbackID)
        }
    }

    /// Preparation has no player or history side effects, so offers can start it immediately.
    func prepareWatchMedia(_ descriptor: WatchMedia, allowHint: Bool = true, onExpiredHint: () -> Void = {}) async throws -> (StreamItem, Bool) {
        try descriptor.validate()
        let start = ProcessInfo.processInfo.systemUptime
        do {
            if allowHint, let hint = descriptor.stream {
                let probeAt = ProcessInfo.processInfo.systemUptime
                let ok = await WatchHintProbe.check(hint)
                try Task.checkCancellation()
                WatchLog.shared.write("hint-probe", ["ok": ok, "ms": (ProcessInfo.processInfo.systemUptime - probeAt) * 1000])
                if ok, let url = URL(string: hint.url) {
                    let item = StreamItem(id: "watch:" + UUID().uuidString, title: descriptor.title, url: url,
                                          referer: hint.referer.flatMap(URL.init(string:)), duration: hint.duration,
                                          qualityHeight: descriptor.qualityHeight,
                                          subtitles: (hint.subtitles ?? []).compactMap { track in
                                              URL(string: track.url).map { SubtitleTrack(label: track.label, url: $0) }
                                          })
                    WatchLog.shared.write("prepare", ["ok": true, "hint": true, "ms": (ProcessInfo.processInfo.systemUptime - start) * 1000])
                    return (item, true)
                }
                onExpiredHint()
            }
            let resolveAt = ProcessInfo.processInfo.systemUptime
            defer { WatchLog.shared.write("resolve", ["ms": (ProcessInfo.processInfo.systemUptime - resolveAt) * 1000]) }
            guard let spec = descriptor.downloadSpec else { throw WatchFailure("Нет карточки видео.") }
            let catalog = try await provider.catalog(at: spec.pageURL)
            let source = try await provider.source(catalog: catalog, voice: spec.voice(in: catalog))
            guard let quality = source.quality(closestTo: spec.qualityHeight) else { throw WatchFailure("Нет доступного качества видео.") }
            try Task.checkCancellation()
            let item = StreamItem(id: "watch:" + UUID().uuidString, title: descriptor.title,
                                  quality: quality, source: source, voiceTitle: spec.voiceTitle)
            WatchLog.shared.write("prepare", ["ok": true, "hint": false, "ms": (ProcessInfo.processInfo.systemUptime - start) * 1000])
            return (item, false)
        } catch {
            if !Task.isCancelled { WatchLog.shared.write("prepare", ["ok": false, "hint": false, "ms": (ProcessInfo.processInfo.systemUptime - start) * 1000]) }
            throw error
        }
    }

    func installWatchMedia(_ source: StreamItem, descriptor: WatchMedia) {
        let record = recordWatchMedia(descriptor)
        if let record { downloadVM.updateStreamURLs(record.id, url: source.url, referer: source.referer, audioURL: source.audioURL) }
        stream(source, downloadItemID: record?.id, watchTogether: true, forRoom: true)
    }

    func resolveWatchMedia(_ descriptor: WatchMedia) async throws {
        beginPlaybackRequest()
        let requestID = playbackID
        isRefreshingSource = true
        defer { if playbackID == requestID { isRefreshingSource = false } }
        let (source, _) = try await prepareWatchMedia(descriptor, allowHint: false)
        try Task.checkCancellation()
        guard playbackID == requestID else { throw CancellationError() }
        installWatchMedia(source, descriptor: descriptor)
    }

    func chooseLocalVideo(onOpen: @escaping () -> Void) {
        if let panel = localVideoPanel { panel.makeKeyAndOrderFront(nil); return }
        let panel = NSOpenPanel()
        panel.title = "Открыть видео"
        panel.prompt = "Открыть видео"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.movie, .video]
        panel.directoryURL = lastLocalDirectory
        localVideoPanel = panel
        panel.begin { [weak self] response in
            guard let self else { return }
            self.localVideoPanel = nil
            guard response == .OK, let url = panel.url else { return }
            self.lastLocalDirectory = url.deletingLastPathComponent()
            self.openLocal(url)
            onOpen()
        }
    }

    /// Standalone files use their own resume identity and never enter download history.
    func openLocal(_ url: URL, watchTogether: Bool = false, forRoom: Bool = false) {
        guard url.isFileURL else { return }
        stream(StreamItem(id: "file:" + url.standardizedFileURL.path,
                          title: url.deletingPathExtension().lastPathComponent, url: url), watchTogether: watchTogether, forRoom: forRoom)
    }

    private func prepareSoloPlayback() {
        guard watchManaged else { return }
        setWatchManaged(false)
        onSoloPlayback?()
    }

    private func releaseLocalScope() {
        if let localScope { localScope.stopAccessingSecurityScopedResource() }
        localScope = nil
    }

    /// Local files stay instant. A failed item must be rebuilt, not merely played again.
    func open(_ item: DownloadItem, forceReload: Bool = false, watchTogether: Bool = false) {
        if !forceReload && !watchTogether { prepareSoloPlayback() }
        if !forceReload { leaveRoomTimeline() }
        guard let file = downloadVM.playableFile(item) else { streamItem(item, watchTogether: watchTogether, reload: forceReload); return }
        let reopeningPosition = self.item?.id == item.id ? pendingResume : nil
        persist()
        beginPlaybackRequest()
        pendingResume = reopeningPosition
        leaveFloating()
        activeItemID = item.id
        if !forceReload, self.item?.id == item.id, self.stream == nil,
           let media = player.currentItem, media.status != .failed {
            observe(media: media)
            if finishedCurrent {
                finishedCurrent = false
                startPlayback(media: media, resumeAt: 0)
            } else if let pendingResume { startPlayback(media: media, resumeAt: pendingResume) }
            else if !watchManaged { player.play() }
            return
        }
        player.replaceCurrentItem(with: nil)
        releaseLocalScope()
        self.stream = nil
        splitAudioLoader = nil
        self.item = item
        fileStart = item.spec?.startTime ?? 0
        duration = item.playbackDuration.map { $0 - fileStart }.flatMap { $0 > 0 ? $0 : nil }
        finishedCurrent = false
        player.automaticallyWaitsToMinimizeStalling = false
        startScope(for: item)
        subtitles.showSidecars(of: file, key: item.id.uuidString)
        let media = AVPlayerItem(url: file)
        media.audioTimePitchAlgorithm = .timeDomain
        observe(media: media)
        player.replaceCurrentItem(with: media)
        let saved = PlaybackResume.position(saved: item.playbackPosition, duration: item.playbackDuration)
            .map { max(0, $0 - fileStart) }
        startPlayback(media: media, resumeAt: saved)
    }

    /// Plays a source just resolved by the card; failures can renew it from its saved page.
    /// `forRoom`: the room's own video (an accepted offer), which starts at the room's time.
    func stream(_ stream: StreamItem, downloadItemID: UUID? = nil, watchTogether: Bool = false, forRoom: Bool = false) {
        if !watchTogether { prepareSoloPlayback() }
        if !forRoom { leaveRoomTimeline() }
        let reopeningPosition = self.stream?.id == stream.id ? pendingResume : nil
        persist()
        beginPlaybackRequest()
        pendingResume = reopeningPosition
        if !watchTogether && !stream.url.isFileURL { openTiming = PlaybackOpenTiming(now: openNow) }
        playStream(stream, downloadItemID: downloadItemID)
    }

    private func playStream(_ stream: StreamItem, downloadItemID: UUID?, resumeAt: Double? = nil, forceReload: Bool = false) {
        leaveFloating()
        let same = self.stream?.id == stream.id && self.stream?.url == stream.url &&
            self.stream?.audioURL == stream.audioURL && activeItemID == downloadItemID
        activeItemID = downloadItemID
        if same, !forceReload, self.item == nil, let media = player.currentItem, media.status != .failed {
            observe(media: media)
            if finishedCurrent {
                finishedCurrent = false
                startPlayback(media: media, resumeAt: 0)
            } else if let pendingResume { startPlayback(media: media, resumeAt: pendingResume) }
            else if !watchManaged { player.play() }
            return
        }
        player.replaceCurrentItem(with: nil)
        releaseLocalScope()
        subtitles.clear()
        self.item = nil
        fileStart = 0
        playbackError = nil
        self.stream = stream
        duration = stream.duration
        finishedCurrent = false
        player.automaticallyWaitsToMinimizeStalling = !stream.url.isFileURL && !watchManaged
        if stream.url.isFileURL {
            if stream.url.startAccessingSecurityScopedResource() { localScope = stream.url }
            guard (try? stream.url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  FileManager.default.isReadableFile(atPath: stream.url.path) else {
                playbackError = "Файл недоступен: \(stream.url.lastPathComponent)"
                releaseLocalScope()
                return
            }
        }
        let subtitleKey = downloadItemID?.uuidString ?? stream.id
        if stream.url.isFileURL { subtitles.showSidecars(of: stream.url, key: subtitleKey) }
        else { subtitles.show(tracks: stream.subtitles, referer: stream.referer, key: subtitleKey) }
        let loader = SplitAudioResourceLoader(stream: stream)
        splitAudioLoader = loader
        let asset = loader?.asset(headers: stream.httpHeaders)
            ?? AVURLAsset(url: stream.url, options: stream.url.isFileURL ? nil : ["AVURLAssetHTTPHeaderFieldsKey": stream.httpHeaders])
        let media = AVPlayerItem(asset: asset)
        if !stream.url.isFileURL { media.preferredForwardBufferDuration = 120 }
        media.audioTimePitchAlgorithm = .timeDomain
        observe(media: media)
        player.replaceCurrentItem(with: media)
        let recorded = downloadItemID.flatMap { id in downloadVM.downloadHistory.first { $0.id == id }?.playbackPosition }
        let saved = PlaybackResume.position(saved: resumeAt ?? recorded
                                           ?? StreamResumeStore.position(for: stream.id, duration: stream.duration),
                                           duration: stream.duration)
        startPlayback(media: media, resumeAt: saved)
    }

    /// Probe the saved source first; its durable card is the bounded fallback.
    func streamItem(_ item: DownloadItem, watchTogether: Bool = false, reload: Bool = false) {
        if !watchTogether { prepareSoloPlayback() }
        if !reload { leaveRoomTimeline() }
        if downloadVM.playableFile(item) != nil { open(item, watchTogether: watchTogether); return }
        let current = downloadVM.downloadHistory.first { $0.id == item.id } ?? item
        let identity = activeItemID == current.id ? stream?.id : nil
        let saved = resumePosition(for: current)
        persist()
        beginPlaybackRequest()
        if !watchTogether { openTiming = PlaybackOpenTiming(now: openNow) }
        if current.spec != nil {
            resolveStream(for: current, identity: identity, resumeAt: saved, allowStored: true)
        } else if let url = current.streamURL {
            openTiming?.found(source: "stored", now: openNow)
            let source = StreamItem(id: current.id.uuidString, title: current.movieName, url: url,
                                    referer: current.streamReferer, duration: current.playbackDuration, audioURL: current.streamAudioURL)
            playStream(source, downloadItemID: current.id, resumeAt: saved, forceReload: true)
        } else {
            player.replaceCurrentItem(with: nil)
            releaseLocalScope()
            subtitles.clear()
            activeItemID = current.id
            self.item = current
            stream = nil
            playbackError = "Нет сохранённого источника. Откройте исходную страницу фильма заново."
        }
    }

    /// Retry always renews a recorded stream, or rebuilds a standalone failed item.
    func retry() {
        if let activeItemID, let record = downloadVM.downloadHistory.first(where: { $0.id == activeItemID }),
           record.spec != nil, stream != nil || downloadVM.playableFile(record) == nil {
            let identity = stream?.id
            let saved = resumePosition(for: record)
            persist()
            beginPlaybackRequest()
            _ = sourceRecovery.claim()
            resolveStream(for: record, identity: identity, resumeAt: saved)
        } else if let stream {
            persist()
            beginPlaybackRequest()
            playStream(stream, downloadItemID: activeItemID, forceReload: true)
        } else if let item { open(item, forceReload: true) }
    }

    private func beginPlaybackRequest() {
        sourceTask?.cancel()
        sourceTask = nil
        playbackID = UUID()
        openTiming = nil
        isRefreshingSource = false
        sourceRecovery = PlaybackSourceRecovery()
        pendingResume = nil
        startupPosition = nil
        startupStage = nil
        startupTitle = nil
        startupSeekInFlight = false
        playbackError = nil
    }

    private func resumePosition(for record: DownloadItem) -> Double? {
        if activeItemID == record.id {
            if let pendingResume { return pendingResume }
            if let current = PlaybackResume.position(saved: player.currentTime().seconds, duration: duration) { return current }
        }
        return record.playbackPosition
    }

    private func resolveStream(for record: DownloadItem, identity: String?, resumeAt: Double?, allowStored: Bool = false) {
        guard let spec = record.spec else { return }
        sourceTask?.cancel()
        player.pause()
        endObservation = nil; statusObservation = nil; failureObservation = nil
        player.replaceCurrentItem(with: nil)
        releaseLocalScope()
        subtitles.clear()
        activeItemID = record.id
        item = record
        stream = nil
        fileStart = 0
        duration = record.playbackDuration
        pendingResume = resumeAt
        startupPosition = watchManaged ? roomStartupPosition : resumeAt
        if !allowStored { startupStage = "Обновляем ссылку…" }
        else { startupStage = record.streamURL == nil || record.streamAudioURL != nil ? "Ищем видео…" : "Проверяем ссылку…" }
        playbackError = nil
        isRefreshingSource = true
        let requestID = playbackID
        sourceTask = Task { [weak self, provider] in
            guard let self else { return }
            defer {
                if self.playbackID == requestID { self.isRefreshingSource = false; self.sourceTask = nil }
            }
            do {
                // Re-resolve dual tracks together, including their subtitles and master attributes.
                let stored = allowStored && record.streamAudioURL == nil ? record.streamURL.map { url in
                    StreamItem(id: identity ?? record.id.uuidString, title: record.movieName, url: url,
                               referer: record.streamReferer, duration: record.playbackDuration)
                } : nil
                let result = try await StreamSourceOpening.choose(stored: stored, probe: { source in
                    await WatchHintProbe.check(WatchStreamHint(url: source.url.absoluteString,
                                                              referer: source.referer?.absoluteString), timeout: 3)
                }, resolve: {
                    guard self.playbackID == requestID, !Task.isCancelled else { throw CancellationError() }
                    if stored != nil { self.startupStage = "Обновляем ссылку…" }
                    let catalog = try await provider.catalog(at: spec.pageURL)
                    let source = try await provider.source(catalog: catalog, voice: spec.voice(in: catalog))
                    guard let quality = source.quality(closestTo: spec.qualityHeight) else {
                        throw MediaFailure("На странице нет доступного качества видео.")
                    }
                    return StreamItem(
                        id: identity ?? "\(spec.pageURL.absoluteString)#\(spec.folderTitles.joined(separator: "/"))#\(spec.voiceTitle ?? "")#\(spec.qualityHeight)",
                        title: record.movieName, quality: quality, source: source, voiceTitle: spec.voiceTitle,
                        duration: source.duration ?? record.playbackDuration)
                })
                guard self.playbackID == requestID else { return }
                let sourceItem = result.source
                let origin = result.stored ? "stored" : (self.openTiming?.source == "stored" || self.openTiming?.source == "fallback" ? "fallback" : "resolved")
                self.openTiming?.found(source: origin, now: self.openNow)
                self.downloadVM.updateStreamURLs(record.id, url: sourceItem.url, referer: sourceItem.referer, audioURL: sourceItem.audioURL)
                self.playStream(sourceItem, downloadItemID: record.id, resumeAt: resumeAt, forceReload: true)
            } catch {
                guard !Task.isCancelled, self.playbackID == requestID else { return }
                self.playbackError = "Не удалось обновить ссылку по исходной странице: \(error.localizedDescription)"
            }
        }
    }

    /// Delayed seeks and duration loads must never start or update another movie.
    private func startPlayback(media: AVPlayerItem, resumeAt: Double?) {
        let requestID = playbackID
        pendingResume = watchManaged || (resumeAt ?? 0) <= 0 ? nil : resumeAt
        startupPosition = watchManaged ? roomStartupPosition : resumeAt
        startupStage = "Загрузка видео…"
        // AVFoundation accepts a pending seek before readiness. This lets HLS load
        // the desired segment first; readiness supplies one bounded exact retry.
        if let target = startupPosition, target > 0 {
            seekStartup(media: media, target: target, requestID: requestID)
        } else if !watchManaged { player.play() }
        loadDuration(media: media, requestID: requestID)
    }

    private func seekStartup(media: AVPlayerItem, target: Double, requestID: UUID, retry: Bool = false) {
        guard !startupSeekInFlight else { return }
        startupSeekInFlight = true
        player.remoteSeek(to: CMTime(seconds: target, preferredTimescale: 600)) { [weak self, weak media] success in
            guard let self, let media, self.playbackID == requestID, self.player.currentItem === media else { return }
            self.startupSeekInFlight = false
            if success {
                self.pendingResume = nil
                if !self.watchManaged { self.player.play() }
            } else if self.watchManaged {
                // Room alignment owns subsequent seeks, including a new barrier during startup.
                return
            } else if media.status == .readyToPlay, !retry {
                self.seekStartup(media: media, target: target, requestID: requestID, retry: true)
            } else if media.status == .readyToPlay, !self.watchManaged {
                // A rejected seek must not play from zero or overwrite the bookmark.
                self.playbackError = "Не удалось перейти к сохранённой позиции. Повторите попытку."
            }
        }
    }

    private func loadDuration(media: AVPlayerItem, requestID: UUID) {
        Task { [weak self] in
            guard let seconds = try? await media.asset.load(.duration).seconds,
                  seconds.isFinite, seconds > 0, let self,
                  self.playbackID == requestID, self.player.currentItem === media else { return }
            self.duration = seconds
        }
    }

    /// The player window closed: the bookmark is saved, the video stays loaded
    /// so that reopening continues from the same place instantly.
    func windowClosed() {
        isWindowOpen = false
        if watchManaged {
            // Stepping away from a shared video: the others keep watching; reopening catches up.
            watchAway?(true); leaveFloating(); persist(); return
        }
        leaveFloating()
        persist()
        sourceTask?.cancel()
        sourceTask = nil
        playbackID = UUID()
        isRefreshingSource = false
        startupSeekInFlight = false
        endObservation = nil; statusObservation = nil; failureObservation = nil
        player.pause()
        if watchManaged, let media = player.currentItem { loadDuration(media: media, requestID: playbackID) }
    }

    /// Moves the video into the mini player floating above every app.
    func enterFloating() {
        guard hasVideo, !isFloating else { return }
        floating.show()
        isFloating = true
    }

    /// The player window is shown again: rejoin the room where it is now.
    func windowOpened() { isWindowOpen = true; if watchManaged { watchAway?(false) } }

    /// Back into the player window, playing on.
    func returnFromFloating() {
        leaveFloating()
        showWindow?()
    }

    /// The mini player's close button pauses, like the system PIP.
    private func closeFloating() {
        if watchManaged { watchAway?(true); persist(); leaveFloating(); return }
        player.pause()
        persist()
        leaveFloating()
    }

    private func leaveFloating() {
        guard isFloating else { return }
        floating.close()
        isFloating = false
    }

    private func observe(media: AVPlayerItem) {
        let requestID = playbackID
        endObservation = NotificationCenter.default
            .publisher(for: NSNotification.Name.AVPlayerItemDidPlayToEndTime, object: media)
            .sink { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.playbackID == requestID, self.player.currentItem === media else { return }
                    self.playbackEnded()
                }
            }
        failureObservation = NotificationCenter.default
            .publisher(for: NSNotification.Name.AVPlayerItemFailedToPlayToEndTime, object: media)
            .sink { [weak self] notification in
                let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
                Task { @MainActor in
                    guard let self, self.playbackID == requestID, self.player.currentItem === media else { return }
                    self.playbackFailed(media: media, error: error)
                }
            }
        statusObservation = media.publisher(for: \.status)
            .sink { [weak self] status in
                Task { @MainActor in
                    guard let self, self.playbackID == requestID, self.player.currentItem === media else { return }
                    if status == .failed { self.playbackFailed(media: media, error: media.error) }
                    else if status == .readyToPlay {
                        self.playbackError = nil
                        if let target = self.pendingResume, !self.startupSeekInFlight {
                            self.seekStartup(media: media, target: target, requestID: requestID)
                        }
                        self.logFirstPlayback()
                    }
                }
            }
    }

    private var openNow: Double { ProcessInfo.processInfo.systemUptime * 1000 }
    private func logFirstPlayback() {
        guard !watchManaged, let fields = openTiming?.firstPlayback(now: openNow,
            ready: player.currentItem?.status == .readyToPlay, playing: player.timeControlStatus == .playing) else { return }
        WatchLog.shared.write("open", fields)
    }

    /// Room stalls use the same one-shot source renewal as failed AVPlayerItems.
    /// If renewal is unavailable/exhausted, PlayerView shows a Russian error.
    func recoverWatchStall() {
        guard watchManaged, !isRefreshingSource, let media = player.currentItem else { return }
        playbackFailed(media: media, error: WatchFailure("Видео долго загружается. Проверьте интернет и откройте видео заново."))
    }

    func showWatchSourceFailure() {
        isRefreshingSource = false
        playbackError = "Источник видео недоступен. Проверьте интернет и повторите попытку."
    }

    private func playbackFailed(media: AVPlayerItem, error: Error?) {
        if watchManaged, isRefreshingSource { return }
        if watchManaged, watchSourceFailed?() == true { return }
        if stream != nil, !sourceRecovery.attempted, let activeItemID,
           let record = downloadVM.downloadHistory.first(where: { $0.id == activeItemID }), record.spec != nil {
            let identity = stream?.id
            let saved = resumePosition(for: record)
            _ = sourceRecovery.claim()
            resolveStream(for: record, identity: identity, resumeAt: saved)
            return
        }
        let message = error?.localizedDescription ?? (stream?.url.isFileURL == true ? "Ошибка воспроизведения файла" : "Ошибка воспроизведения потока")
        playbackError = sourceRecovery.attempted ? "Видео недоступно и после обновления ссылки. \(message)" : message
    }

    private func playbackEnded() {
        finishedCurrent = true
        if let item {
            downloadVM.markPlaybackFinished(item.id)
        } else if let stream {
            StreamResumeStore.clear(for: stream.id)
            if let activeItemID {
                downloadVM.markPlaybackFinished(activeItemID)
            }
        }
    }

    private func persist(position: Double? = nil) {
        guard !isRefreshingSource, pendingResume == nil, (!watchManaged || startupStage == nil), player.currentItem?.status == .readyToPlay else { return }
        let position = position ?? player.currentTime().seconds
        guard position.isFinite, position > 0 else { return }
        if finishedCurrent {
            // Keep completion cleared until the viewer seeks back into the video.
            guard let duration, position < duration * 0.95 else { return }
            finishedCurrent = false
        }
        if let item {
            downloadVM.savePlayback(item.id, position: position + fileStart, duration: duration.map { $0 + fileStart })
        } else if let stream {
            StreamResumeStore.save(for: stream.id, position: position, duration: duration)
            if let activeItemID {
                downloadVM.savePlayback(activeItemID, position: position, duration: duration)
            }
        }
    }

    private func startScope(for item: DownloadItem) {
        guard let base = try? downloadVM.directoryURL(of: item),
              base.startAccessingSecurityScopedResource() else { return }
        scopes.insert(base)
    }
}
