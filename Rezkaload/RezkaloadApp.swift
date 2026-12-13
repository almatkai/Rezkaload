//
//  RezkaloadApp.swift
//  Rezkaload
//
//  Created by Almat Kairatov on 25.07.2024.
//

import SwiftUI

@main
struct RezkaloadApp: App {
    @StateObject private var directoryVM = DirectoryViewModel()
    @StateObject private var downloadVM: DownloadViewModel
    @StateObject private var player: PlayerViewModel
    @StateObject private var watch: WatchTogetherController
    @StateObject private var updates: AppUpdater

    init() {
        let downloads = DownloadViewModel()
        _downloadVM = StateObject(wrappedValue: downloads)
        let playback = PlayerViewModel(downloadVM: downloads)
        _player = StateObject(wrappedValue: playback)
        _watch = StateObject(wrappedValue: WatchTogetherController(player: playback))
        _updates = StateObject(wrappedValue: AppUpdater(downloads: downloads))
    }

    var body: some Scene {
        WindowGroup {
            ContentView(directoryVM: directoryVM, downloadVM: downloadVM, player: player, watch: watch)
        }
        .commands {
            LocalVideoCommands(player: player, watch: watch)
            CommandGroup(after: .appInfo) {
                Button("Проверить обновления…") { updates.checkForUpdates() }
                    .disabled(!updates.canCheckForUpdates)
                Toggle("Проверять обновления автоматически", isOn: Binding(
                    get: { updates.automaticallyChecksForUpdates }, set: { updates.setAutomaticChecks($0) }
                ))
            }
        }
        Settings {
            DownloadSettingsView(directoryVM: directoryVM, downloadVM: downloadVM)
        }
        Window("Плеер", id: "player") {
            PlayerView(player: player, watch: watch)
        }
        .defaultSize(width: 960, height: 540)
    }
}

/// Shared preferences live in a native Settings window (Rezkaload → Настройки… / ⌘,).
private struct DownloadSettingsView: View {
    @ObservedObject var directoryVM: DirectoryViewModel
    @ObservedObject var downloadVM: DownloadViewModel

    var body: some View {
        Form {
            Section("Сохранение видео") {
                LabeledContent("Папка по умолчанию") {
                    VStack(alignment: .trailing, spacing: 8) {
                        Text(directoryVM.directory?.path ?? "Не выбрана")
                            .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                            .help(directoryVM.directory?.path ?? "")
                        Button("Выбрать папку…") { directoryVM.chooseDirectory { _ in } }
                    }
                }
                Picker("Формат", selection: $downloadVM.format) {
                    ForEach(OutputFormat.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Toggle("Сохранять субтитры", isOn: $downloadVM.subtitles)
                Toggle("Создавать папки для сериалов и сезонов", isOn: $downloadVM.seriesFolders)
                Text("Эти параметры применяются к новым загрузкам. Папка и формат уже добавленных видео не изменятся.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Очередь и скорость") {
                Picker("Одновременные загрузки", selection: $downloadVM.maxConcurrent) {
                    ForEach(1...4, id: \.self) { Text("\($0) видео").tag($0) }
                }
                Picker("Потоки на видео по умолчанию", selection: $downloadVM.parallelism) {
                    ForEach(1...16, id: \.self) { Text("\($0)").tag($0) }
                }
                Text("Изменения работают во время скачивания. Для отдельного видео потоки можно задать в его строке. Уже начатые запросы завершаются; новые используют выбранный лимит.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("При уменьшении числа одновременных загрузок лишние видео возвращаются в очередь с сохранением полученных частей.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Логи") {
                let logs = WatchLog.shared.file.deletingLastPathComponent()
                LabeledContent("Папка") {
                    VStack(alignment: .trailing, spacing: 8) {
                        Text(logs.path).lineLimit(2).truncationMode(.middle).textSelection(.enabled).help(logs.path)
                        HStack {
                            Button("Скопировать путь") {
                                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(logs.path, forType: .string)
                            }
                            Button("Открыть в Finder") {
                                try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
                                NSWorkspace.shared.open(logs)
                            }
                        }
                    }
                }
                Text("Если что-то не работает, пришлите файлы watch.log и sync.log из этой папки. В sync.log каждые 5 секунд совместного просмотра записано отставание от общей шкалы комнаты.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped).padding(12).frame(width: 570, height: 600)
    }
}

private struct LocalVideoCommands: Commands {
    let player: PlayerViewModel
    @ObservedObject var watch: WatchTogetherController
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("Открыть видео…") {
                player.chooseLocalVideo {
                    openWindow(id: "player")
                    NSApp.activate()
                }
            }
            .keyboardShortcut("o", modifiers: .command)
            Button("Смотреть вместе…") {
                // The panel opens where you are: over the player, or in the main window.
                if NSApp.keyWindow?.identifier?.rawValue.hasPrefix("player") == true { watch.showsSheet = true }
                else { watch.showsMainSheet = true }
                NSApp.activate()
            }
            .keyboardShortcut("w", modifiers: [.command, .shift])
        }
    }
}
