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

    /// Brings the player window to the front; the window sets it when it appears.
    var showWindow: (() -> Void)?

    let player = AVPlayer()

    private let downloadVM: DownloadViewModel
    private var timeObserver: Any?
    private var endObservation: AnyCancellable?
    private var statusObservation: AnyCancellable?
    // Security scopes stay open for the session: reopening an already loaded
    // video must keep working after its window was closed.
    private var scopes: Set<URL> = []
    private var finishedCurrent = false
    /// Where a local file begins in the whole video: bookmarks stay on the
    /// video's timeline, so a part downloaded from 1:24:50 shares them with streaming.
    private var fileStart: Double = 0
    private lazy var floating = FloatingPlayerController(
        player: player,
        onReturn: { [weak self] in self?.returnFromFloating() },
        onClose: { [weak self] in self?.closeFloating() }
    )

    init(downloadVM: DownloadViewModel) {
        self.downloadVM = downloadVM
        // Local files start instantly, so a resume does not wait for buffering.
        player.automaticallyWaitsToMinimizeStalling = false
        player.actionAtItemEnd = .pause
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 5, preferredTimescale: 600), queue: .main
        ) { [weak self] time in
            Task { @MainActor in self?.persist(position: time.seconds) }
        }
    }

    var title: String { stream?.title ?? item?.movieName ?? "Плеер" }
    var hasVideo: Bool { player.currentItem != nil }
    var isStreaming: Bool { stream != nil }

    /// Plays the video, continuing from the saved bookmark when there is one.
    /// Opening the video that is already loaded just continues playing it.
    /// If the local file is not downloaded or missing, falls back immediately to online streaming.
    func open(_ item: DownloadItem) {
        if let file = downloadVM.playableFile(item) {
            leaveFloating()
            activeItemID = item.id
            if self.item?.id == item.id && self.stream == nil {
                if finishedCurrent {
                    player.seek(to: .zero) { _ in }
                    finishedCurrent = false
                }
                player.play()
                return
            }
            persist()
            self.stream = nil
            self.playbackError = nil
            self.item = item
            fileStart = item.spec?.startTime ?? 0
            duration = item.playbackDuration.map { $0 - fileStart }.flatMap { $0 > 0 ? $0 : nil }
            finishedCurrent = false
            player.automaticallyWaitsToMinimizeStalling = false
            startScope(for: item)

            let media = AVPlayerItem(url: file)
            observe(media: media)
            player.replaceCurrentItem(with: media)

            if let saved = PlaybackResume.position(saved: item.playbackPosition, duration: item.playbackDuration)
                .map({ $0 - fileStart }), saved > 0 {
                Task { @MainActor in
                    await player.seek(to: CMTime(seconds: saved, preferredTimescale: 600),
                                      toleranceBefore: .zero, toleranceAfter: .zero)
                    player.play()
                }
            } else {
                player.play()
            }
            // The row needs the duration for «осталось ~18 мин»; local files load it quickly.
            Task { [weak self] in
                guard let seconds = try? await media.asset.load(.duration).seconds,
                      seconds.isFinite, seconds > 0 else { return }
                self?.duration = seconds
            }
        } else {
            // Local file is not on disk: immediately stream online without error!
            streamItem(item)
        }
    }

    /// Streams an HLS video directly from the network without downloading.
    func stream(_ stream: StreamItem, downloadItemID: UUID? = nil) {
        leaveFloating()
        activeItemID = downloadItemID
        if self.stream?.id == stream.id && self.item == nil {
            if finishedCurrent {
                player.seek(to: .zero) { _ in }
                finishedCurrent = false
            }
            player.play()
            return
        }
        persist()
        self.item = nil
        fileStart = 0
        self.playbackError = nil
        self.stream = stream
        duration = stream.duration
        finishedCurrent = false
        // Online streams need stalling minimization enabled to buffer before playback.
        player.automaticallyWaitsToMinimizeStalling = true

        let asset = AVURLAsset(url: stream.url, options: ["AVURLAssetHTTPHeaderFieldsKey": stream.httpHeaders])
        let media = AVPlayerItem(asset: asset)
        observe(media: media)
        player.replaceCurrentItem(with: media)

        let savedPosition = StreamResumeStore.position(for: stream.id, duration: stream.duration)
            ?? (downloadItemID.flatMap { id in downloadVM.downloadHistory.first { $0.id == id }?.playbackPosition })
        if let saved = PlaybackResume.position(saved: savedPosition, duration: stream.duration) {
            Task { @MainActor in
                await player.seek(to: CMTime(seconds: saved, preferredTimescale: 600),
                                  toleranceBefore: .zero, toleranceAfter: .zero)
                player.play()
            }
        } else {
            player.play()
        }

        Task { [weak self] in
            guard let seconds = try? await media.asset.load(.duration).seconds,
                  seconds.isFinite, seconds > 0 else { return }
            self?.duration = seconds
        }
    }

    /// Streams or plays a recorded item from the history list.
    func streamItem(_ item: DownloadItem) {
        if downloadVM.playableFile(item) != nil {
            open(item)
            return
        }
        if let streamURL = item.streamURL {
            let streamItem = StreamItem(
                id: item.spec.map { "\($0.pageURL.absoluteString)#\($0.folderTitles.joined(separator: "/"))#\($0.voiceTitle ?? "")#\($0.qualityHeight)" } ?? item.id.uuidString,
                title: item.movieName,
                url: streamURL,
                referer: item.streamReferer,
                duration: item.playbackDuration,
                qualityHeight: item.spec?.qualityHeight,
                subtitles: []
            )
            stream(streamItem, downloadItemID: item.id)
            return
        }
        guard let spec = item.spec else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let catalog = try await CinemarProvider().catalog(at: spec.pageURL)
                let source = try await CinemarProvider().source(catalog: catalog, voice: spec.voice(in: catalog))
                guard let quality = source.quality(closestTo: spec.qualityHeight) else { return }
                let streamItem = StreamItem(
                    id: "\(spec.pageURL.absoluteString)#\(spec.folderTitles.joined(separator: "/"))#\(spec.voiceTitle ?? "")#\(spec.qualityHeight)",
                    title: spec.displayName,
                    url: quality.url,
                    referer: source.referer,
                    duration: source.duration,
                    qualityHeight: quality.height,
                    subtitles: source.subtitles
                )
                self.downloadVM.updateStreamURLs(item.id, url: quality.url, referer: source.referer)
                self.stream(streamItem, downloadItemID: item.id)
            } catch {
                self.playbackError = error.localizedDescription
            }
        }
    }

    /// Retries playing the current stream or file if an error occurred.
    func retry() {
        if let stream { self.stream(stream) }
        else if let item { self.open(item) }
    }

    /// The player window closed: the bookmark is saved, the video stays loaded
    /// so that reopening continues from the same place instantly.
    func windowClosed() {
        leaveFloating()
        persist()
        player.pause()
    }

    /// Moves the video into the mini player floating above every app.
    func enterFloating() {
        guard hasVideo, !isFloating else { return }
        floating.show()
        isFloating = true
    }

    /// Back into the player window, playing on.
    func returnFromFloating() {
        leaveFloating()
        showWindow?()
    }

    /// The mini player's close button pauses, like the system PIP.
    private func closeFloating() {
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
        endObservation = NotificationCenter.default
            .publisher(for: NSNotification.Name.AVPlayerItemDidPlayToEndTime, object: media)
            .sink { [weak self] _ in Task { @MainActor in self?.playbackEnded() } }

        statusObservation = media.publisher(for: \.status)
            .sink { [weak self] status in
                Task { @MainActor in
                    guard let self else { return }
                    if status == .failed {
                        self.playbackError = media.error?.localizedDescription ?? "Ошибка воспроизведения потока"
                    } else if status == .readyToPlay {
                        self.playbackError = nil
                    }
                }
            }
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
        let position = position ?? player.currentTime().seconds
        guard position.isFinite, position > 0 else { return }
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
