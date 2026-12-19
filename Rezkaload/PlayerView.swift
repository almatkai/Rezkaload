import AVKit
import Combine
import SwiftUI

/// The in-app player window: a video surface with the system controls and
/// the button that moves the video into the floating mini player.
/// Supports streaming directly from the app as well as playing downloaded local files.
struct PlayerView: View {
    @ObservedObject var player: PlayerViewModel
    @ObservedObject var watch: WatchTogetherController
    @Environment(\.openWindow) private var openWindow

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsStartup = false

    var body: some View {
        Group {
            if player.isFloating {
                VStack(spacing: 12) {
                    Image(systemName: "pip").font(.system(size: 42)).foregroundStyle(.secondary)
                    Text("Видео в мини-плеере").foregroundStyle(.secondary)
                    Button("Вернуть в окно") { player.returnFromFloating() }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if player.hasVideo || player.isRefreshingSource || player.playbackError != nil {
                ZStack {
                    if player.hasVideo { PlayerStage(player: player, watch: watch) }
                    else { Color.black }
                    if player.playbackError == nil, let stage = player.startupStage {
                        VStack(spacing: 10) {
                            Group {
                                if reduceMotion {
                                    Image(systemName: "hourglass").font(.system(size: 16))
                                        .foregroundStyle(.white.opacity(0.55))
                                } else {
                                    ProgressView().controlSize(.regular)
                                        .environment(\.colorScheme, .dark)
                                        .tint(.white.opacity(0.85))
                                }
                            }.frame(width: 20, height: 20)
                            VStack(spacing: 4) {
                                Text(stage)
                                    .font(.system(size: 13)).foregroundStyle(.white.opacity(0.9))
                                if let caption = player.startupCaption {
                                    Text(caption).font(.system(size: 12)).foregroundStyle(.white.opacity(0.55))
                                }
                            }
                        }.frame(maxWidth: 360).opacity(showsStartup ? 1 : 0)
                            .allowsHitTesting(false).transition(.opacity)
                    }
                    if player.startupStage != nil, player.playbackError == nil {
                        VStack {
                            Spacer()
                            HStack(spacing: 12) {
                                Text(player.startupPosition.map(PlaybackResume.clock) ?? "--:--")
                                if let duration = player.duration, duration.isFinite, duration > 0 {
                                    ProgressView(value: min(max(player.startupPosition ?? 0, 0), duration), total: duration)
                                        .progressViewStyle(.linear).tint(.white.opacity(0.45))
                                } else { Spacer() }
                                Text(player.duration.flatMap { $0.isFinite && $0 > 0 ? PlaybackResume.clock($0) : nil } ?? "--:--")
                            }.font(.system(size: 12).monospacedDigit()).foregroundStyle(.white.opacity(0.7))
                                .padding(.horizontal, 24).padding(.bottom, 16)
                        }.allowsHitTesting(false)
                            .transaction { $0.animation = nil }
                    }
                    if let error = player.playbackError {
                        VStack(spacing: 12) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 36))
                                .foregroundStyle(.orange)
                            Text("Не удалось воспроизвести видео")
                                .font(.headline)
                            Text(error)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 24)
                            Button("Повторить") {
                                if player.watchManaged { watch.retryMedia() }
                                else { player.retry() }
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        .padding(24)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                    }
                }
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "play.rectangle").font(.system(size: 42)).foregroundStyle(.secondary)
                    Text("Выберите «Смотреть онлайн» в карточке видео, «Смотреть» у загруженного файла или откройте своё видео (⌘O).")
                        .foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 640, minHeight: 360)
        // No toolbar: a window with one keeps the title bar on screen in full screen.
        // «Смотреть вместе» lives in the player's gear menu and under ⇧⌘W.
        .sheet(isPresented: $watch.showsSheet) { WatchTogetherView(watch: watch) }
        .task(id: player.startupStage != nil) {
            showsStartup = false
            guard player.startupStage != nil else { return }
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { showsStartup = true }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: player.startupStage == nil)
        .navigationTitle(player.title)
        .onAppear {
            player.windowOpened()
            player.showWindow = {
                openWindow(id: "player")
                NSApp.activate()
            }
        }
        .onDisappear { player.windowClosed() }
    }
}

/// The video with the mini player button in the top-left corner, where the
/// system PIP button used to be; it shows while the pointer moves over the video.
private struct PlayerStage: View {
    @ObservedObject var player: PlayerViewModel
    @ObservedObject var watch: WatchTogetherController
    @State private var showsButton = false
    @State private var hideButton: Task<Void, Never>?

    var body: some View {
        PlayerSurface(player: player.player, subtitles: player.subtitles, watch: watch, isStarting: player.startupStage != nil, onFirstFrame: { player.displayedFirstFrame() })
            .overlay(alignment: .topLeading) {
                Button { player.enterFloating() } label: {
                    Image(systemName: "pip.enter")
                        .font(.system(size: 17, weight: .medium))
                        .frame(width: 52, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .help("Мини-плеер (⌥⌘P)")
                .keyboardShortcut("p", modifiers: [.command, .option])
                .padding(12)
                .opacity(showsButton ? 1 : 0)
                .animation(.easeOut(duration: 0.2), value: showsButton)
            }
            .onContinuousHover { phase in
                hideButton?.cancel()
                switch phase {
                case .active:
                    showsButton = true
                    hideButton = Task {
                        try? await Task.sleep(for: .seconds(3))
                        if !Task.isCancelled { showsButton = false }
                    }
                case .ended:
                    showsButton = false
                }
            }
    }
}

/// AVKit's own view: timeline, volume, speed and fullscreen. Its PIP is off:
/// the system PIP window cannot be moved with trackpad gestures, the app's
/// mini player can.
struct PlayerSurface: NSViewRepresentable {
    let player: AVPlayer
    var subtitles: SubtitleController?
    var watch: WatchTogetherController?
    var isStarting = false
    var onFirstFrame: (() -> Void)?

    @MainActor final class Coordinator {
        let pinch = PinchToFullScreen()
        var menu: SubtitleMenu?
        var roomMenu: WatchGearMenu?
        var overlay: SubtitleOverlayView?
        var frameObservation: NSKeyValueObservation?
        var frameTask: Task<Void, Never>?
        var needsFirstFrame = false
        var onFirstFrame: (() -> Void)?

        func signalFirstFrameIfNeeded(_ view: AVPlayerView) {
            guard needsFirstFrame, view.isReadyForDisplay, frameTask == nil else { return }
            frameTask = Task { @MainActor [weak self, weak view] in
                guard let self else { return }
                defer { self.frameTask = nil }
                guard !Task.isCancelled, self.needsFirstFrame, view?.isReadyForDisplay == true else { return }
                self.onFirstFrame?()
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> AVPlayerView {
        let view = PlayerSurfaceView()
        view.player = player
        context.coordinator.needsFirstFrame = isStarting
        context.coordinator.onFirstFrame = onFirstFrame
        context.coordinator.frameObservation = view.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak coordinator = context.coordinator] view, _ in
            Task { @MainActor [weak view] in if let view { coordinator?.signalFirstFrameIfNeeded(view) } }
        }

        // The default/inline controls add a full-frame dimming scrim on macOS 26.
        // Floating controls keep their own background without darkening the movie.
        view.controlsStyle = isStarting ? .none : .floating
        view.videoGravity = .resizeAspect
        view.allowsPictureInPicturePlayback = false
        context.coordinator.pinch.attach(to: view)
        if let watch { context.coordinator.roomMenu = WatchGearMenu(watch: watch, view: view) }
        if let subtitles { addSubtitles(subtitles, to: view, context.coordinator) }
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        let style: AVPlayerViewControlsStyle = isStarting ? .none : .floating
        if nsView.controlsStyle != style { nsView.controlsStyle = style }
        context.coordinator.needsFirstFrame = isStarting
        context.coordinator.onFirstFrame = onFirstFrame
        context.coordinator.roomMenu?.refresh()
        context.coordinator.signalFirstFrameIfNeeded(nsView)
    }

    /// Between the picture and AVKit's panel, so the panel stays clickable.
    private func addSubtitles(_ subtitles: SubtitleController, to view: AVPlayerView, _ coordinator: Coordinator) {
        coordinator.menu = SubtitleMenu(controller: subtitles) { [weak view, weak room = coordinator.roomMenu] menu in
            if let room { room.subtitles = menu; room.refresh() } else { view?.actionPopUpButtonMenu = menu }
        }
        guard let container = view.contentOverlayView else { return }
        let overlay = SubtitleOverlayView(controller: subtitles, draggable: true, minimumFont: 15)
        overlay.frame = container.bounds
        overlay.autoresizingMask = [.width, .height]
        container.addSubview(overlay)
        coordinator.overlay = overlay
    }

    static func dismantleNSView(_ nsView: AVPlayerView, coordinator: Coordinator) {
        coordinator.frameTask?.cancel()
        coordinator.frameObservation?.invalidate()
        coordinator.pinch.detach()
        coordinator.overlay?.detach()
        coordinator.menu = nil
    }
}

/// SwiftUI leaves the player window without full screen (the green button
/// only zooms); a video window needs it.
private final class PlayerSurfaceView: AVPlayerView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window.map(PinchToFullScreen.allowFullScreen)
    }
}

/// Fingers apart on the trackpad enter full screen, fingers together leave it,
/// once per gesture. AVPlayerView ignores the pinch, so a local monitor catches it.
@MainActor
final class PinchToFullScreen {
    private static let threshold: CGFloat = 0.15

    private var monitor: Any?
    private var scale: CGFloat = 0
    private var handled = false

    func attach(to view: NSView) {
        monitor = NSEvent.addLocalMonitorForEvents(matching: .magnify) { [weak self, weak view] event in
            let point = event.locationInWindow
            let (phase, magnification, eventWindow) = (event.phase, event.magnification, event.window)
            let consumed = MainActor.assumeIsolated {
                guard let self, let view, let window = view.window, eventWindow === window,
                      view.bounds.contains(view.convert(point, from: nil)) else { return false }
                self.handle(phase: phase, magnification: magnification, in: window)
                return true
            }
            return consumed ? nil : event
        }
    }

    func detach() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    static func allowFullScreen(_ window: NSWindow) {
        window.collectionBehavior.remove(.fullScreenNone)
        window.collectionBehavior.insert(.fullScreenPrimary)
    }

    private func handle(phase: NSEvent.Phase, magnification: CGFloat, in window: NSWindow) {
        if phase == .began {
            scale = 0
            handled = false
        }
        scale += magnification
        guard !handled else { return }
        let fullScreen = window.styleMask.contains(.fullScreen)
        if (scale > Self.threshold && !fullScreen) || (scale < -Self.threshold && fullScreen) {
            handled = true
            Self.allowFullScreen(window)
            window.toggleFullScreen(nil)
        }
    }
}

@MainActor
final class WatchGearMenu: NSObject {
    let watch: WatchTogetherController
    weak var view: AVPlayerView?
    private var signature: String?
    private var changes: AnyCancellable?
    var subtitles: NSMenu? { didSet { signature = nil } }
    init(watch: WatchTogetherController, view: AVPlayerView) {
        self.watch = watch; self.view = view; super.init(); refresh()
        // The representable's reference inputs stay identical across room updates.
        // Subscribe directly rather than depending on SwiftUI to updateNSView.
        changes = watch.objectWillChange.merge(with: watch.player.objectWillChange)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
    }
    func refresh() {
        let next = "\(watch.partnerStatus)|\(watch.currentIsShared)|\(watch.isHost)|\(watch.sharedByMe)|\(watch.connected)|\(watch.player.hasVideo)"
        guard signature != next else { return }
        signature = next
        let menu = (subtitles?.copy() as? NSMenu) ?? NSMenu()
        menu.autoenablesItems = false
        menu.addItem(.separator())
        for title in ["Смотреть вместе", watch.partnerStatus] {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: ""); item.isEnabled = false; menu.addItem(item)
        }
        if !watch.currentIsShared {
            add("Показать этот фильм " + (watch.partnerName ?? "собеседнику"), #selector(share), to: menu, enabled: watch.canShare && watch.player.hasVideo)
        }
        if watch.currentIsShared {
            add(watch.sharedByMe ? "Смотреть одному" : "Выйти из совместного просмотра", #selector(alone), to: menu, enabled: watch.connected)
        }
        add("Настройки совместного просмотра…", #selector(settings), to: menu)
        view?.actionPopUpButtonMenu = menu
    }
    private func add(_ title: String, _ action: Selector, to menu: NSMenu, enabled: Bool = true) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: ""); item.target = self; item.isEnabled = enabled; menu.addItem(item)
    }
    @objc private func share() { watch.shareCurrentWhenConnected() }
    /// The sender takes the video out of the room; the other participant only steps out of it.
    @objc private func alone() { watch.watchAlone(removeFromRoom: watch.sharedByMe) }
    @objc private func settings() { watch.showsSheet = true }
}
