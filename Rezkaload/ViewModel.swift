//
//  ViewModel.swift
//  Rezkaload
//
//  Created by Almat Kairatov on 25.07.2024.
//

import Foundation
import Combine
import AppKit
import SwiftUI
import NotificationCenter
import UserNotifications

class DownloadViewModel: ObservableObject {
    @Published var downloadHistory: [DownloadItem] = [] {
        didSet {
            saveToUserDefaults()
        }
    }
    @Published var alertMessage = ""
    @Published var alertTitle = ""
    @Published var showAlert = false
    @Published var language: DownloadItem.Language = .ru
    @Published var selectedItems: [DownloadItem] = []
    @Published var showClaerCachePopOver = false
    @Published var cacheSize: String = "0"

    init() {
        loadFromUserDefaults()
    }
    
    func createDownloadItemAndDownload(
        url: String,
        movieName: String,
        directory: URL,
        numberOfThreads: Int,
        movieLength: Int) {
            let urlParts = url.split(separator: ":seg-").map(String.init)
            
            guard urlParts.count == 2 else {
                self.alertTitle = "Invalid URL"
                self.alertMessage = "URL is not in the correct format"
                self.showAlert = true
                return
            }
            
            let finalFileURL = directory.appendingPathComponent("\(self.language == .ru ? "" : "[\(self.language.rawValue)] ")\(movieName).ts")
            let downloadItem = addDownloadItem(url: url, movieName: movieName, directory: directory.path, timeSpend: "", filePath: finalFileURL, numberOfThreads: numberOfThreads, movieLength: movieLength, language: language)
            
            downloadVideo(downloadItem: downloadItem)
    }
    
    private var cancellables = Set<AnyCancellable>()
    func downloadVideo(downloadItem: DownloadItem) {
        var downloadItem = downloadItem
        let urlParts = downloadItem.url.split(separator: ":seg-").map(String.init)
        
        guard urlParts.count == 2 else {
            self.alertTitle = "Invalid URL"
            self.alertMessage = "URL is not in the correct format"
            self.showAlert = true
            return
        }
        
        let tempDirectory = FileManager.default.temporaryDirectory
        let tempFileURL = tempDirectory.appendingPathComponent("\(downloadItem.language == .ru ? "" : "[\(self.language.rawValue)] ")\(downloadItem.movieName).ts")
        print(tempDirectory.path())
        
        print("Download item filepath --- ", downloadItem.filePath)
        
        
        guard FileManager.default.isWritableFile(atPath: tempDirectory.path) else {
            self.updateDownloadItem(downloadItem, status: .failed)
            self.alertTitle = "No write permission"
            self.alertMessage = "No write permission for the temporary directory. Please check your permissions."
            self.showAlert = true
            return
        }
        
        updateDownloadItem(downloadItem, status: .downloading)
        
        $downloadHistory
            .sink { [weak self] _ in
                guard let self = self else { return }
                if let index = self.downloadHistory.firstIndex(where: { $0.id == downloadItem.id }) {
                    downloadItem = self.downloadHistory[index]
                }
            }
            .store(in: &cancellables)
        
        let urlBase = "\(urlParts[0]):seg-"
        let urlEnding = "-v1-a1.ts"
        let group = DispatchGroup()
        var segmentsQueue = [(index: Int, data: Data)]()
        let queueAccess = DispatchQueue(label: "queueAccess")
        var errorAccured = false
        
        DispatchQueue.global(qos: .background).async {
            var run = true
            var start = downloadItem.currentSegment
            var end = downloadItem.numberOfThreads + start - 1
            let startDate = Date()
            
            while run {
                for i in start...end {
                    if downloadItem.status == .failed {
                        DispatchQueue.main.async {
                            self.findCachedDataSize()
                            self.downloadHistory.removeAll { $0.id == downloadItem.id }
                            self.removeFile(at: tempFileURL)
                        }
                        print("RUN FALSE HERE")
                        run = false
                        return
                    }
                    guard let segmentUrl = URL(string: "\(urlBase)\(i)\(urlEnding)") else { return }
                    group.enter()
                    self.downloadSegment(url: segmentUrl, completion: { result, stop, error in
                        defer { group.leave() }
                        if let error = error {
                            print("ERROR IN DOWNLOAD: \(error.localizedDescription)")
                            self.alertTitle = "Download Failed"
                            self.alertMessage = "Failed to download " + downloadItem.movieName + "\n" + error.localizedDescription
                            self.showAlert = true
                            errorAccured = true
                            run = false
                            
                            self.findCachedDataSize()
                            return
                        }
                        if error == nil, !stop, let data = result {
                            print("Downloaded segment \(i)")
                            queueAccess.async {
                                segmentsQueue.append((index: i, data: data))
                                segmentsQueue.sort { $0.index < $1.index }
                            }
                        }
                    })
                }
                
                group.wait()
                
                queueAccess.sync {
                    if !segmentsQueue.isEmpty {
                        do {
                            let joinedData = segmentsQueue
                                .map(\.data)
                                .reduce(Data(), +)
                            
                            if FileManager.default.fileExists(atPath: tempFileURL.path) {
                                let fileHandle = try FileHandle(forWritingTo: tempFileURL)
                                fileHandle.seekToEndOfFile()
                                fileHandle.write(joinedData)
                                fileHandle.closeFile()
                            } else {
                                try joinedData.write(to: tempFileURL, options: .atomic)
                            }
                            
                            segmentsQueue.removeAll()
                        } catch {
                            print("An error occurred: \(error)")
                        }
                    } else {
                        run = false
                    }
                }
                
                start += downloadItem.numberOfThreads
                end += downloadItem.numberOfThreads
                
                if downloadItem.movieLength != 0, !errorAccured {
                    
                    downloadItem.progress = Int(Double(start * 6) / Double(downloadItem.movieLength) * 100)
                    self.updateDownloadItem(downloadItem, status: .downloading, progress: downloadItem.progress, currentSegment: start)
                    
                }
            }
            
            group.notify(queue: .global()) {
                do {
                    if !errorAccured {
                        if FileManager.default.fileExists(atPath: downloadItem.filePath.path) {
                            try FileManager.default.removeItem(at: downloadItem.filePath)
                        }
                        try FileManager.default.moveItem(at: tempFileURL, to: downloadItem.filePath)
                        self.handleMergedData(startDate: startDate, downloadItem: downloadItem)
                    } else {
                        DispatchQueue.main.async {
                            self.updateDownloadItem(downloadItem, status: .continue)
                        }
                    }
                } catch {
                    print("Failed to move file to final directory: \(error)")
                    self.findCachedDataSize()
                    DispatchQueue.main.async {
                        self.updateDownloadItem(downloadItem, status: .failed)
                    }
                }
            }
        }
    }

    private func handleMergedData(startDate: Date, downloadItem: DownloadItem) {
        let endTime = Date()
        let timeInterval = endTime.timeIntervalSince(startDate)
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.hour, .minute, .second]
        formatter.unitsStyle = .positional
        formatter.zeroFormattingBehavior = .pad
        let timeSpent = formatter.string(from: timeInterval) ?? "00:00:00"

        DispatchQueue.main.async {
            self.updateDownloadItem(downloadItem, status: .completed, timeSpent: timeSpent)
            
            self.showNotification(title: downloadItem.movieName, subtitle: "Download completed")
            self.findCachedDataSize()
            print("Download completed and merged.")
        }
    }

    private func downloadSegment(url: URL, retryCount: Int = 3, completion: @escaping (Data?, Bool, Error?) -> Void) {
        URLSession.shared.dataTask(with: url) { data, response, error in
            print("DOWNLOAD")
            if let error = error {
                print("DEBUG URL: \(url)")
                print(error.localizedDescription)
                if retryCount > 1 {
                    self.downloadSegment(url: url, retryCount: retryCount - 1, completion: completion)
                } else {
                    completion(nil, false, error)
                }
                return
            }
            
            guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 404 else {
                print("404")
                completion(nil, true, nil)
                return
            }
            print(httpResponse.statusCode)
            completion(data, false, nil)
        }.resume()
    }
    
    func showNotification(title: String, subtitle: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.subtitle = subtitle
        content.sound = UNNotificationSound.default

        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)

        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                print("Error sending notification: \(error.localizedDescription)")
            } else {
                print("Notification sent successfully")
            }
        }
    }
    
    func askNotificationPermission() async {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        
        if settings.authorizationStatus == .authorized {
            print("Notification permission already granted")
            return
        }
        do {
            try await center.requestAuthorization(options: [.alert, .sound, .badge])
        } catch {
            print(error.localizedDescription)
        }
    }
    
    func updateAllItems(to status: DownloadItem.DownloadStatus) {
        for index in self.downloadHistory.indices {
            if self.downloadHistory[index].status == .downloading || self.downloadHistory[index].status == .continue {
                DispatchQueue.main.async {
                    self.updateDownloadItem(self.downloadHistory[index], status: status)
                }
            }
        }
    }
    
    func findCachedDataSize() {
        let fileManager = FileManager.default
        let tempDirectory = FileManager.default.temporaryDirectory.path()
        var size: Double = 0
        do {
            let files = try fileManager.contentsOfDirectory(atPath: tempDirectory)
            for file in files {
                if file.hasSuffix(".ts") {
                    let filePath = (tempDirectory as NSString).appendingPathComponent(file)
                    let attributes = try fileManager.attributesOfItem(atPath: filePath)
                    if let fileSize = attributes[FileAttributeKey.size] as? Double {
                        size += fileSize
                    }
                }
            }
        } catch {
            print("Error finding cached data size: \(error)")
        }
        cacheSize = ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
    }
}

/// File related functions
extension DownloadViewModel {
    func addDownloadItem(url: String, movieName: String, directory: String, timeSpend: String, filePath: URL, numberOfThreads: Int, movieLength: Int, language: DownloadItem.Language) -> DownloadItem {
        let newItem = DownloadItem(url: url, movieName: movieName, status: .downloading, progress: -1, filePath: filePath, timeSpend: timeSpend, numberOfThreads: numberOfThreads, movieLength: movieLength, language: language)
        downloadHistory.insert(newItem, at: 0)
        return newItem
    }

    func updateDownloadItem(_ item: DownloadItem, status: DownloadItem.DownloadStatus, progress: Int = -1, timeSpent: String = "", currentSegment: Int? = nil) {
        DispatchQueue.main.async {
            if let index = self.downloadHistory.firstIndex(where: { $0.id == item.id }) {
                let updatedItem = self.downloadHistory[index]
                updatedItem.status = status
                updatedItem.progress = progress
                updatedItem.timeSpend = timeSpent
                if let currentSegment = currentSegment {
                    updatedItem.currentSegment = currentSegment
                }
                self.downloadHistory[index] = updatedItem
            }
        }
    }
    
    func removeDownloadItem(_ item: DownloadItem) {
        DispatchQueue.main.async {
            withAnimation{
                self.downloadHistory.removeAll { $0.id == item.id }
            }
        }
    }
    
    func removeDownloadItemAndData(_ item: DownloadItem) {
        removeAllRelatedFiles(of: item)
        DispatchQueue.main.async {
            withAnimation{
                self.downloadHistory.removeAll { $0.id == item.id }
            }
        }
    }
    
    func removeAllDownloadItems() {
        DispatchQueue.main.async {
            withAnimation{
                self.downloadHistory.removeAll()
            }
        }
    }
    
    func removeAllDownloadItemsAndData() {
        for item in downloadHistory {
            removeAllRelatedFiles(of: item)
        }
        DispatchQueue.main.async {
            withAnimation{
                self.downloadHistory.removeAll()
            }
        }
    }
    
    func removeAllRelatedFiles(of item: DownloadItem) {
        let tempDirectory = FileManager.default.temporaryDirectory
        let tempFileURL = tempDirectory.appendingPathComponent("\(item.language == .ru ? "" : "[\(self.language.rawValue)] ")\(item.movieName).ts")
        removeFile(at: tempFileURL)
        removeFile(at: item.filePath)
    }
    
    func removeFile(at path: URL) {
        do {
            try FileManager.default.removeItem(at: path)
            findCachedDataSize()
        } catch {
            print("Failed to delete file: \(error.localizedDescription)")
        }
    }

    func openInFinder(_ filePath: URL, index: Int) {
        guard FileManager.default.fileExists(atPath: filePath.path) else {
            downloadHistory[index].fileExist = false
            downloadHistory = downloadHistory
            return
        }
        NSWorkspace.shared.selectFile(
            filePath.path,
            inFileViewerRootedAtPath: "")
    }
    
    private func saveToUserDefaults() {
        if let encoded = try? JSONEncoder().encode(downloadHistory) {
            UserDefaults.standard.set(encoded, forKey: "downloadHistory")
        }
    }
    
    private func loadFromUserDefaults() {
        if let savedHistory = UserDefaults.standard.data(forKey: "downloadHistory"),
           let decodedHistory = try? JSONDecoder().decode([DownloadItem].self, from: savedHistory) {
            downloadHistory = decodedHistory
        }
    }
    
    func cleanUpTemporaryFiles() {
        let fileManager = FileManager.default
        let tempDirectory = FileManager.default.temporaryDirectory.path()
        
        do {
            let files = try fileManager.contentsOfDirectory(atPath: tempDirectory)
            for file in files {
                if file.hasSuffix(".ts") {
                    let filePath = (tempDirectory as NSString).appendingPathComponent(file)
                    try fileManager.removeItem(atPath: filePath)
                }
            }
            self.findCachedDataSize()
            self.updateAllItems(to: .failed)
            
        } catch {
            print("Error cleaning up temporary files: \(error)")
        }
    }
}
