import AVKit
import SwiftUI

/// The in-app player window: a video surface with the system controls and
/// the button that moves the video into the floating mini player.
/// Supports streaming directly from the app as well as playing downloaded local files.
struct PlayerView: View {
    @ObservedObject var player: PlayerViewModel
    @ObservedObject var watch: WatchTogetherController
    @Environment(\.openWindow) private var openWindow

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
                    if player.hasVideo { PlayerStage(player: player) }
                    else { Color.black }
                    if player.isRefreshingSource {
                        VStack(spacing: 12) {
                            ProgressView().controlSize(.large)
                            Text("Обновляем ссылку на видео…").foregroundStyle(.secondary)
                        }
                    } else if let error = player.playbackError {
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
                                if watch.isActive { watch.retryMedia() }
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
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if watch.isActive { WatchTransportView(watch: watch, player: player) }
            else if let error = watch.error {
                HStack {
                    Label(error, systemImage: "exclamationmark.triangle").font(.callout)
                    Spacer()
                    Button("Смотреть вместе…") { watch.showsSheet = true }
                }.padding(12)
            }
        }
        .frame(minWidth: 640, minHeight: 360)
        .toolbar {
            Button { watch.showsSheet = true } label: { Label("Смотреть вместе", systemImage: "person.2") }
        }
        .sheet(isPresented: $watch.showsSheet) { WatchTogetherView(watch: watch) }
        .navigationTitle(player.title)
        .onAppear {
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
    @State private var showsButton = false
    @State private var hideButton: Task<Void, Never>?

    var body: some View {
        PlayerSurface(player: player.player, subtitles: player.subtitles, roomMode: player.watchManaged)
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
    var roomMode = false

    @MainActor final class Coordinator {
        let pinch = PinchToFullScreen()
        var menu: SubtitleMenu?
        var overlay: SubtitleOverlayView?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> AVPlayerView {
        let view = PlayerSurfaceView()
        view.player = player
        view.roomMode = roomMode
        // The default/inline controls add a full-frame dimming scrim on macOS 26.
        // Floating controls keep their own background without darkening the movie.
        view.controlsStyle = roomMode ? .none : .floating
        view.videoGravity = .resizeAspect
        view.allowsPictureInPicturePlayback = false
        context.coordinator.pinch.attach(to: view)
        if let subtitles { addSubtitles(subtitles, to: view, context.coordinator) }
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        nsView.controlsStyle = roomMode ? .none : .floating
        (nsView as? PlayerSurfaceView)?.roomMode = roomMode
    }

    /// Between the picture and AVKit's panel, so the panel stays clickable.
    private func addSubtitles(_ subtitles: SubtitleController, to view: AVPlayerView, _ coordinator: Coordinator) {
        coordinator.menu = SubtitleMenu(controller: subtitles) { [weak view] in view?.actionPopUpButtonMenu = $0 }
        guard let container = view.contentOverlayView else { return }
        let overlay = SubtitleOverlayView(controller: subtitles, draggable: true, minimumFont: 15)
        overlay.frame = container.bounds
        overlay.autoresizingMask = [.width, .height]
        container.addSubview(overlay)
        coordinator.overlay = overlay
    }

    static func dismantleNSView(_ nsView: AVPlayerView, coordinator: Coordinator) {
        coordinator.pinch.detach()
        coordinator.overlay?.detach()
        coordinator.menu = nil
    }
}

/// SwiftUI leaves the player window without full screen (the green button
/// only zooms); a video window needs it.
private final class PlayerSurfaceView: AVPlayerView {
    var roomMode = false
    // AVKit keyboard shortcuts must not bypass the routed room controls.
    override func keyDown(with event: NSEvent) {
        if roomMode { nextResponder?.keyDown(with: event) }
        else { super.keyDown(with: event) }
    }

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
