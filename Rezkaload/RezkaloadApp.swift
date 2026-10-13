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
    @StateObject private var updates: AppUpdater

    init() {
        let downloads = DownloadViewModel()
        _downloadVM = StateObject(wrappedValue: downloads)
        _updates = StateObject(wrappedValue: AppUpdater(downloads: downloads))
    }

    var body: some Scene {
        WindowGroup {
            ContentView(directoryVM: directoryVM, downloadVM: downloadVM)
        }
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Проверить обновления…") { updates.checkForUpdates() }
                    .disabled(!updates.canCheckForUpdates)
                Toggle("Проверять обновления автоматически", isOn: Binding(
                    get: { updates.automaticallyChecksForUpdates }, set: { updates.setAutomaticChecks($0) }
                ))
            }
        }
    }
}
