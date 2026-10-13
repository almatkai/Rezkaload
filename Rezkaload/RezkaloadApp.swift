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

    init() {
        let downloads = DownloadViewModel()
        _downloadVM = StateObject(wrappedValue: downloads)
        _player = StateObject(wrappedValue: PlayerViewModel(downloadVM: downloads))
    }

    var body: some Scene {
        WindowGroup {
            ContentView(directoryVM: directoryVM, downloadVM: downloadVM, player: player)
        }
        Window("Плеер", id: "player") {
            PlayerView(player: player)
        }
        .defaultSize(width: 960, height: 540)
    }
}
