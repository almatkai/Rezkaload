import AVFoundation
import SwiftUI

/// A native, deliberately small room dialog. There is no default public service.
struct WatchTogetherView: View {
    @ObservedObject var watch: WatchTogetherController
    @Environment(\.dismiss) private var dismiss
    @State private var joinCode = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Смотреть вместе").font(.title2)
                Spacer()
                Button("Готово") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if watch.isActive {
                if watch.code != nil {
                    HStack {
                        Text(watch.formattedCode).font(.title3.monospaced()).textSelection(.enabled)
                        Button(watch.hostedAddress == nil ? "Скопировать" : "Скопировать приглашение") {
                            NSPasteboard.general.clearContents()
                            let invitation = watch.hostedAddress.map { "\($0) \(watch.formattedCode)" } ?? watch.formattedCode
                            NSPasteboard.general.setString(invitation, forType: .string)
                        }
                    }
                }
                if let address = watch.hostedAddress {
                    Text(address).font(.body.monospaced()).textSelection(.enabled)
                    Text("Второй участник должен быть в вашей сети Tailscale")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text(watch.status).foregroundStyle(.secondary)
                ForEach(watch.peers, id: \.id) { peer in
                    HStack {
                        Text(peer.name + (peer.isHost ? " (создатель)" : ""))
                        Spacer()
                        Text(!peer.connected ? "Нет связи" : peer.buffering ? "Буферизация" : peer.ready ? "Готов" : "Не готов")
                            .foregroundStyle(.secondary)
                    }
                }
                Divider()
                Text(watch.media?.title ?? "Видео ещё не выбрано").font(.headline)
                if watch.media?.kind == "local" {
                    Text("Выберите тот же файл. Передаётся только название, длительность и хеш трёх выборок; сам файл и путь остаются на Mac.")
                        .font(.callout).foregroundStyle(.secondary)
                    Button("Выбрать такой же файл…") { watch.chooseMatchingFile() }
                } else if watch.media?.kind == "catalog" {
                    Button("Заново открыть карточку видео") { watch.retryMedia() }.disabled(!watch.connected)
                }
                if watch.isHost {
                    Button("Показать текущее видео обоим") { watch.shareCurrent() }
                        .disabled(!watch.connected || !watch.player.hasVideo)
                    Text("Откройте видео в приложении, затем явно отправьте его в комнату. Прямые ссылки .m3u8 не поддерживаются.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button("Выйти") { watch.leave() }
                    Spacer()
                    if watch.isHost { Button("Закрыть комнату", role: .destructive) { watch.leave(closeRoom: true) } }
                }
            } else {
                TextField("Ваше имя", text: $watch.name).textFieldStyle(.roundedBorder)
                Button(watch.startingHost ? "Запуск комнаты…" : "Создать комнату на этом Mac (Tailscale)") { watch.createOnThisMac() }
                    .disabled(watch.startingHost)
                Text("Второй участник должен быть в вашей сети Tailscale")
                    .font(.caption).foregroundStyle(.secondary)
                Divider()
                TextField("Приглашение или адрес", text: $watch.server)
                    .textFieldStyle(.roundedBorder).accessibilityLabel("Приглашение или адрес")
                    .onChange(of: watch.server) { _, value in
                        if let invitation = try? WatchProtocol.parseInvite(value), let code = invitation.code {
                            joinCode = code; watch.server = invitation.endpoint.absoluteString
                        }
                    }
                Text("Вставьте приглашение с Mac или укажите адрес внешнего WSS-сервера.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    TextField("Код комнаты", text: $joinCode).textFieldStyle(.roundedBorder)
                        .onSubmit { watch.connect(code: joinCode) }
                    Button("Подключиться") { watch.connect(code: joinCode) }.disabled(joinCode.isEmpty || watch.startingHost)
                }
                Button("Создать на внешнем сервере") { watch.connect() }.disabled(watch.startingHost)
                Text("Только два участника. Видео каждый загружает самостоятельно; громкость и субтитры остаются личными.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let error = watch.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }
        }
        .padding(24).frame(width: 510)
    }
}

/// All room-mode transport, including keyboard access, goes through server commands.
/// Native AVKit is unchanged in solo mode and hidden only while this bar is present.
struct WatchTransportView: View {
    @ObservedObject var watch: WatchTogetherController
    @ObservedObject var player: PlayerViewModel
    @State private var seekPosition = 0.0
    @State private var dragging = false

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Button { watch.showsSheet = true } label: { Label(watch.status, systemImage: "person.2") }
                Spacer()
                if let error = watch.error { Text(error).font(.caption).foregroundStyle(.red).lineLimit(2) }
            }
            HStack(spacing: 12) {
                Button { watch.control("seek", value: watch.position - 10) } label: { Image(systemName: "gobackward.10") }
                    .keyboardShortcut(.leftArrow, modifiers: []).accessibilityLabel("Назад 10 секунд обоим")
                Button { watch.control("toggle") } label: { Image(systemName: watch.timeline?.paused == false ? "pause.fill" : "play.fill") }
                    .keyboardShortcut(.space, modifiers: []).accessibilityLabel("Общая пауза или воспроизведение")
                Button { watch.control("seek", value: watch.position + 10) } label: { Image(systemName: "goforward.10") }
                    .keyboardShortcut(.rightArrow, modifiers: []).accessibilityLabel("Вперёд 10 секунд обоим")
                Text(PlaybackResume.clock(watch.position)).monospacedDigit().font(.caption)
                Slider(value: $seekPosition, in: 0...max(1, watch.commonDuration), onEditingChanged: { editing in
                    dragging = editing
                    if !editing { watch.control("seek", value: seekPosition) }
                }).accessibilityLabel("Общая позиция видео")
                Picker("Скорость", selection: Binding(get: { watch.timeline?.rate ?? 1 }, set: { watch.control("rate", value: $0) })) {
                    ForEach([0.5, 0.75, 1, 1.25, 1.5, 1.75, 2], id: \.self) { Text("\($0, specifier: "%g")×").tag($0) }
                }.labelsHidden().frame(width: 80).accessibilityLabel("Общая скорость")
            }.disabled(!watch.canControl)
            HStack {
                Image(systemName: "speaker.wave.2").foregroundStyle(.secondary)
                Slider(value: Binding(get: { Double(player.player.volume) }, set: { player.player.volume = Float($0) }), in: 0...1)
                    .frame(width: 110).accessibilityLabel("Личная громкость")
                WatchSubtitleMenu(subtitles: player.subtitles)
                Spacer()
                Text("Громкость и субтитры — только у вас").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .onAppear { seekPosition = watch.position }
        .onChange(of: watch.position) { _, value in if !dragging { seekPosition = min(value, max(1, watch.commonDuration)) } }
    }
}

private struct WatchSubtitleMenu: View {
    @ObservedObject var subtitles: SubtitleController
    var body: some View {
        Menu("Субтитры") {
            Button("Выключены") { subtitles.select(nil) }
            ForEach(subtitles.options, id: \.id) { option in
                Button(option.label) { subtitles.select(option.id) }
            }
            Divider()
            Button("Открыть файл…") { subtitles.chooseFile() }
            Button("Сбросить положение") { subtitles.resetPosition() }
        }.fixedSize()
    }
}
