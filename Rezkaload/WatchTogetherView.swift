import SwiftUI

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
            if let partner = watch.partnerName {
                Text((partner.contains(",") ? "Участники: " : "Собеседник: ") + partner).font(.headline)
                Text(watch.partnerStatus).foregroundStyle(.secondary)
                Text(watch.media?.title ?? "Видео ещё не выбрано")
            } else {
                Text("Ваше имя").font(.callout).foregroundStyle(.secondary)
                TextField("Ваше имя", text: $watch.name).textFieldStyle(.roundedBorder)
                if !watch.isActive {
                    Button(watch.startingHost ? "Запуск…" : "Пригласить собеседника") { watch.createOnThisMac() }
                        .disabled(watch.startingHost)
                }
            }
            if let address = watch.hostedAddress, watch.code != nil {
                Text("\(address) \(watch.formattedCode)").font(.body.monospaced()).textSelection(.enabled)
                Button("Скопировать приглашение") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString("\(address) \(watch.formattedCode)", forType: .string)
                }
            }
            Text(watch.status).font(.callout).foregroundStyle(.secondary)
            Text("Пригласить можно нескольких человек (до 7): отправьте им это приглашение. Tailscale должен быть включён у всех, в одной сети.")
                .font(.caption).foregroundStyle(.secondary)
            if watch.localChoiceNeeded { Button("Выбрать свою копию файла…") { watch.chooseMatchingFile() } }
            if watch.partnerName != nil { Button("Забыть собеседника", role: .destructive) { watch.forgetPartner() } }
            if watch.isActive || watch.startingHost {
                Button("Отключить совместный просмотр") { watch.disable() }
            }
            DisclosureGroup("Подключиться к другой комнате") {
                VStack(alignment: .leading, spacing: 10) {
                    TextField("Ваше имя", text: $watch.name).textFieldStyle(.roundedBorder)
                    TextField("Приглашение или адрес WSS-сервера", text: $watch.server).textFieldStyle(.roundedBorder)
                    TextField("Код (если приглашение содержит только адрес)", text: $joinCode).textFieldStyle(.roundedBorder)
                    HStack {
                        Button("Подключиться") { watch.connect(code: joinCode.isEmpty ? nil : joinCode) }
                        Button("Создать на внешнем сервере") { watch.connect() }
                    }.disabled(watch.isActive || watch.startingHost)
                }.padding(.top, 10)
            }
            if let error = watch.error { Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
        }.padding(24).frame(width: 510)
    }
}
