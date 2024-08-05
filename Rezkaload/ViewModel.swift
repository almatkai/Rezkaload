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

class DownloadItem: ObservableObject, Codable {
    let id: UUID
    var url: String
    var movieName: String
    @Published var status: DownloadStatus
    @Published var progress: Int
    @Published var filePath: URL?
    var directory: String
    var timeSpend: String
    var downloadedDate: Date
    @Published var isSelected: Bool
    
    enum CodingKeys: String, CodingKey {
        case id, url, movieName, status, progress, filePath, directory, timeSpend, downloadedDate, isSelected
    }
    
    enum DownloadStatus: String, Codable {
        case downloading = "Downloading"
        case completed = "Completed"
        case failed = "Failed"
        
        var status: Bool {
            switch self {
            case .downloading:
                return true
            case .completed:
                return false
            case .failed:
                return false
            }
        }
    }
    
    init(url: String, movieName: String, status: DownloadStatus, progress: Int, filePath: URL? = nil, directory: String, timeSpend: String, downloadedDate: Date = Date(), isSelected: Bool = false) {
        self.id = UUID()
        self.url = url
        self.movieName = movieName
        self.status = status
        self.progress = progress
        self.filePath = filePath
        self.directory = directory
        self.timeSpend = timeSpend
        self.downloadedDate = downloadedDate
        self.isSelected = isSelected
    }
    
    required init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        url = try container.decode(String.self, forKey: .url)
        movieName = try container.decode(String.self, forKey: .movieName)
        status = try container.decode(DownloadStatus.self, forKey: .status)
        progress = try container.decode(Int.self, forKey: .progress)
        filePath = try container.decodeIfPresent(URL.self, forKey: .filePath)
        directory = try container.decode(String.self, forKey: .directory)
        timeSpend = try container.decode(String.self, forKey: .timeSpend)
        downloadedDate = try container.decode(Date.self, forKey: .downloadedDate)
        isSelected = try container.decode(Bool.self, forKey: .isSelected)
    }
    
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(url, forKey: .url)
        try container.encode(movieName, forKey: .movieName)
        try container.encode(status, forKey: .status)
        try container.encode(progress, forKey: .progress)
        try container.encode(filePath, forKey: .filePath)
        try container.encode(directory, forKey: .directory)
        try container.encode(timeSpend, forKey: .timeSpend)
        try container.encode(downloadedDate, forKey: .downloadedDate)
        try container.encode(isSelected, forKey: .isSelected)
    }
}


class DownloadViewModel: ObservableObject {
    @Published var downloadHistory: [DownloadItem] = [] {
        didSet {
            saveToUserDefaults()
        }
    }
    @Published var alertMessage = ""
    @Published var alertTitle = ""
    @Published var showAlert = false
    @Published var isEnglish = false
    @Published var selectedItems: [DownloadItem] = []
    @Published var showClaerCachePopOver = false
    @Published var cacheSize: String = "0"

    init() {
        loadFromUserDefaults()
    }
    
    func addDownloadItem(url: String, movieName: String, directory: String, timeSpend: String, filePath: URL? = nil) -> DownloadItem {
        let newItem = DownloadItem(url: url, movieName: movieName, status: .downloading, progress: -1, filePath: filePath, directory: directory, timeSpend: timeSpend)
        downloadHistory.insert(newItem, at: 0)
        return newItem
    }

    func updateDownloadItem(_ item: DownloadItem, status: DownloadItem.DownloadStatus, progress: Int = -1, filePath: URL? = nil, timeSpent: String = "") {
        DispatchQueue.main.async {
            if let index = self.downloadHistory.firstIndex(where: { $0.id == item.id }) {
                let updatedItem = self.downloadHistory[index]
                updatedItem.status = status
                updatedItem.progress = progress
                if let filePath = filePath {
                    updatedItem.filePath = filePath
                }
                updatedItem.timeSpend = timeSpent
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
        if let path = item.filePath {
            removeFile(at: path)
            print("Remove cache 2")
        } else {
            print("File path is missing")
        }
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
            if let path = item.filePath {
                removeFile(at: path)
            }
        }
        DispatchQueue.main.async {
            withAnimation{
                self.downloadHistory.removeAll()
            }
        }
    }
    
    func removeFile(at pathUrl: URL) {
        let fileManager = FileManager.default
        
        do {
            try fileManager.removeItem(at: pathUrl)
            findCachedDataSize()
        } catch {
            print("Failed to delete file: \(error.localizedDescription)")
            self.alertTitle = "Failed to delete file"
            self.alertMessage = "Failed to delete file: \(error.localizedDescription)"
            self.showAlert = true
        }
    }


    func openInFinder(_ filePath: String, item: DownloadItem) {
        guard FileManager.default.fileExists(atPath: filePath) else {
            self.alertTitle = "File does not exist"
            self.alertMessage = "File does not exist at the selected path."
            self.showAlert = true
            downloadHistory.removeAll { $0.id == item.id }
            return
        }
        NSWorkspace.shared.selectFile(filePath, inFileViewerRootedAtPath: "")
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
        } catch {
            print("Error cleaning up temporary files: \(error)")
        }
    }
    
    private var cancellables = Set<AnyCancellable>()
    func downloadVideo(url: String, movieName: String, 
                       directory: URL, numberOfThreads: Int,
                       movieLength: Int) {
        let urlParts = url.split(separator: ":seg-").map(String.init)
        
        guard urlParts.count == 2 else {
            self.alertTitle = "Invalid URL"
            self.alertMessage = "URL is not in the correct format"
            self.showAlert = true
            return
        }
        
        let tempDirectory = FileManager.default.temporaryDirectory
        let tempFileURL = tempDirectory.appendingPathComponent("\(self.isEnglish ? "[Eng] " : "")\(movieName).ts")
        print(tempDirectory.path())
        
        var downloadItem = addDownloadItem(url: url, movieName: movieName, directory: directory.path, timeSpend: "", filePath: tempFileURL)
        
        print("Download item filepath", downloadItem.filePath  ?? "Missing file path")
        
        let finalFileURL = directory.appendingPathComponent("\(self.isEnglish ? "[Eng] " : "")\(movieName).ts")
        
        guard FileManager.default.isWritableFile(atPath: tempDirectory.path) else {
            self.updateDownloadItem(downloadItem, status: .failed)
            self.alertTitle = "No write permission"
            self.alertMessage = "No write permission for the temporary directory. Please check your permissions."
            self.showAlert = true
            return
        }
        
        updateDownloadItem(downloadItem, status: .downloading, filePath: tempFileURL)
        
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
            var start = 1
            var end = numberOfThreads
            let startDate = Date()
            
            while run {
                for i in start...end {
                    if downloadItem.status == .failed {
                        DispatchQueue.main.async {
                            self.findCachedDataSize()
                            self.downloadHistory.removeAll { $0.id == downloadItem.id }
                            self.removeFile(at: tempFileURL)
                        }
                        run = false
                        return
                    }
                    guard let segmentUrl = URL(string: "\(urlBase)\(i)\(urlEnding)") else { return }
                    group.enter()
                    self.downloadSegment(url: segmentUrl, completion: { result, stop, error in
                        defer { group.leave() }
                        if let error = error {
                            self.alertTitle = "Download Failed"
                            self.alertMessage = "Failed to download " + movieName + "\n" + error.localizedDescription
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
                
                start += numberOfThreads
                end += numberOfThreads
                
                if movieLength != 0 {
                    downloadItem.progress = Int(Double(start * 6) / Double(movieLength) * 100)
                    self.updateDownloadItem(downloadItem, status: .downloading, progress: downloadItem.progress, filePath: tempFileURL)
                }
            }
            
            group.notify(queue: .main) {
                do {
                    if !errorAccured {
                        if FileManager.default.fileExists(atPath: finalFileURL.path) {
                            try FileManager.default.removeItem(at: finalFileURL)
                        }
                        try FileManager.default.moveItem(at: tempFileURL, to: finalFileURL)
                        self.handleMergedData(at: finalFileURL, startDate: startDate, downloadItem: downloadItem)
                    } else {
                        
                        DispatchQueue.main.async {
                            self.removeFile(at: tempFileURL)
                            self.updateDownloadItem(downloadItem, status: .failed)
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

    private func handleMergedData(at fileUrl: URL, startDate: Date, downloadItem: DownloadItem) {
        let endTime = Date()
        let timeInterval = endTime.timeIntervalSince(startDate)
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.hour, .minute, .second]
        formatter.unitsStyle = .positional
        formatter.zeroFormattingBehavior = .pad
        let timeSpent = formatter.string(from: timeInterval) ?? "00:00:00"

        DispatchQueue.main.async {
            self.updateDownloadItem(downloadItem, status: .completed, filePath: fileUrl, timeSpent: timeSpent)
            
            self.showNotification(title: downloadItem.movieName, subtitle: "Download completed")
            
            print("Download completed and merged.")
        }
    }

    private func downloadSegment(url: URL, retryCount: Int = 2, completion: @escaping (Data?, Bool, Error?) -> Void) {
        URLSession.shared.dataTask(with: url) { data, response, error in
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
                completion(nil, true, nil)
                return
            }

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
    
    func updateAllDownloadingToFailed() {
        for index in self.downloadHistory.indices {
            if self.downloadHistory[index].status == .downloading {
                DispatchQueue.main.async {
                    self.updateDownloadItem(self.downloadHistory[index], status: .failed)
                }
                if let filePath = self.downloadHistory[index].filePath {
                    self.removeFile(at: filePath)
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
