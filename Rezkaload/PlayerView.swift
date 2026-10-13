import AVKit
import SwiftUI

/// The in-app player window: a video surface with the system controls,
/// including the Picture in Picture button.
struct PlayerView: View {
    @ObservedObject var player: PlayerViewModel

    var body: some View {
        Group {
            if player.hasVideo {
                PlayerSurface(player: player.player)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "play.rectangle").font(.system(size: 42)).foregroundStyle(.secondary)
                    Text("Выберите «Смотреть» у загруженного видео.").foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 640, minHeight: 360)
        .navigationTitle(player.title)
        .onDisappear { player.windowClosed() }
    }
}

/// AVKit's own view: timeline, volume, speed, fullscreen and the PIP button.
/// The system PIP window floats above all apps and is moved anywhere with the
/// trackpad or the mouse.
struct PlayerSurface: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .default
        view.videoGravity = .resizeAspect
        view.allowsPictureInPicturePlayback = true
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {}
}
