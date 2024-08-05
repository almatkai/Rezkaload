//
//  RezkaloadApp.swift
//  Rezkaload
//
//  Created by Almat Kairatov on 25.07.2024.
//

import SwiftUI

@main
struct RezkaloadApp: App {
    @StateObject var directoryVM = DirectoryViewModel()
    @StateObject var downloadVM = DownloadViewModel()
    var body: some Scene {
        WindowGroup {
            ContentView(directoryVM: directoryVM, downloadVM: downloadVM)
        }
    }
}
