//
//  DirectoryViewModel.swift
//  Rezkaload
//
//  Created by Almat Kairatov on 27.07.2024.
//

import SwiftUI

@MainActor
class DirectoryViewModel: ObservableObject {
    @Published var directory: URL?
    private var hasDirectoryLease = false

    init() {
        loadSavedDirectory()
    }

    func chooseDirectory(completion: @escaping (Bool) -> Void) {
        let openPanel = NSOpenPanel()
        openPanel.allowsMultipleSelection = false
        openPanel.canChooseDirectories = true
        openPanel.canCreateDirectories = true
        openPanel.canChooseFiles = false
        openPanel.prompt = "Select"
        
        openPanel.begin { [weak self] response in
            guard let self = self else { return }
            if response == .OK, let url = openPanel.url {
                self.stopAccessingDirectory()
                self.directory = url
                self.hasDirectoryLease = url.startAccessingSecurityScopedResource()
                self.saveBookmark(url: url)
                completion(true)
            } else {
                completion(false)
            }
        }
    }

    private func saveBookmark(url: URL) {
        do {
            let bookmark = try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
            UserDefaults.standard.set(bookmark, forKey: "directoryBookmark")
            print("Bookmark saved successfully.")
        } catch {
            print("Error saving bookmark: \(error)")
        }
    }

    private func loadSavedDirectory() {
        guard let bookmarkData = UserDefaults.standard.data(forKey: "directoryBookmark") else {
            print("No bookmark data found.")
            return
        }
        var isStale = false
        
        do {
            let url = try URL(resolvingBookmarkData: bookmarkData, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &isStale)
            if isStale {
                saveBookmark(url: url)
            }
            
            if url.startAccessingSecurityScopedResource() {
                hasDirectoryLease = true
                directory = url
            } else {
                print("Failed to access security scoped resource.")
            }
        } catch {
            print("Error loading bookmark: \(error)")
        }
    }

    func stopAccessingDirectory() {
        if hasDirectoryLease { directory?.stopAccessingSecurityScopedResource() }
        hasDirectoryLease = false
    }

    func clearUserDefaults() {
        let defaults = UserDefaults.standard
        if let appDomain = Bundle.main.bundleIdentifier {
            defaults.removePersistentDomain(forName: appDomain)
        }
        stopAccessingDirectory()
        directory = nil
        print("UserDefaults cleared.")
    }
}

