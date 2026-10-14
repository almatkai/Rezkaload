import AVFoundation
import Combine
import Foundation

/// One player window over the downloads history: continues from the saved
/// bookmark, saves the position while watching, and moves the video into the
/// floating mini player above everything.
@MainActor
final class PlayerViewModel: ObservableObject {
    @Published private(set) var item: DownloadItem?
    @Published private(set) var duration: Double?
    @Published private(set) var isFloating = false

    /// Brings the player window to the front; the window sets it when it appears.
    var showWindow: (() -> Void)?

    let player = AVPlayer()

    private let downloadVM: DownloadViewModel
    private var timeObserver: Any?
    private var endObservation: AnyCancellable?
    // Security scopes stay open for the session: reopening an already loaded
    // video must keep working after its window was closed.
    private var scopes: Set<URL> = []
    private var finishedCurrent = false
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

    var title: String { item?.movieName ?? "Плеер" }
    var hasVideo: Bool { player.currentItem != nil }

    /// Plays the video, continuing from the saved bookmark when there is one.
    /// Opening the video that is already loaded just continues playing it.
    func open(_ item: DownloadItem) {
        guard let file = downloadVM.playableFile(item) else { return }
        // «Смотреть» plays in the window it opens.
        leaveFloating()
        if self.item?.id == item.id {
            if finishedCurrent {
                player.seek(to: .zero) { _ in }
                finishedCurrent = false
            }
            player.play()
            return
        }
        persist()
        self.item = item
        duration = item.playbackDuration
        finishedCurrent = false
        startScope(for: item)

        let media = AVPlayerItem(url: file)
        player.replaceCurrentItem(with: media)
        endObservation = NotificationCenter.default
            .publisher(for: NSNotification.Name.AVPlayerItemDidPlayToEndTime, object: media)
            .sink { [weak self] _ in Task { @MainActor in self?.playbackEnded() } }

        if let saved = PlaybackResume.position(saved: item.playbackPosition, duration: item.playbackDuration) {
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

    private func playbackEnded() {
        finishedCurrent = true
        guard let item else { return }
        downloadVM.markPlaybackFinished(item.id)
    }

    private func persist(position: Double? = nil) {
        guard let item else { return }
        let position = position ?? player.currentTime().seconds
        guard position.isFinite, position > 0 else { return }
        downloadVM.savePlayback(item.id, position: position, duration: duration)
    }

    private func startScope(for item: DownloadItem) {
        guard let base = try? downloadVM.directoryURL(of: item),
              base.startAccessingSecurityScopedResource() else { return }
        scopes.insert(base)
    }
}
