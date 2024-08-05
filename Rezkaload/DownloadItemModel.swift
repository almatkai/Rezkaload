//
//  DownloadItemModel.swift
//  Rezkaload
//
//  Created by Almat Kairatov on 03.08.2024.
//

import Foundation
import SwiftUI

//class DownloadItem: ObservableObject, Codable {
//    let id: UUID
//    var url: String
//    var movieName: String
//    @Published var status: DownloadStatus
//    @Published var progress: Int
//    @Published var filePath: URL?
//    var directory: URL
//    var timeSpend: TimeInterval
//    var downloadedDate: Date
//    @Published var isSelected: Bool
//    @Published var lastSegment: Int
//    var numberOfThreads: Int
//    var isEnglish: Bool
//    var movieLength: Int
//    
//    enum CodingKeys: String, CodingKey {
//        case id, url, movieName, status, progress, filePath, directory, timeSpend, downloadedDate, isSelected, lastSegment, numberOfThreads, isEnglish, movieLength
//    }
//    
//    enum DownloadStatus: String, Codable {
//        case downloading = "Downloading"
//        case completed = "Completed"
//        case failed = "Failed"
//        case continueDownloading = "Continue downloading"
//        case failedTry = "Failed, try again"
//    }
//    
//    init(url: String, movieName: String, status: DownloadStatus, progress: Int, filePath: URL? = nil, directory: URL, timeSpend: TimeInterval, downloadedDate: Date = Date(), isSelected: Bool = false, lastSegment: Int = 0, numberOfThreads: Int = 8, isEnglish: Bool, movieLength: Int) {
//        self.id = UUID()
//        self.url = url
//        self.movieName = movieName
//        self.status = status
//        self.progress = progress
//        self.filePath = filePath
//        self.directory = directory
//        self.timeSpend = timeSpend
//        self.downloadedDate = downloadedDate
//        self.isSelected = isSelected
//        self.lastSegment = lastSegment
//        self.numberOfThreads = numberOfThreads
//        self.isEnglish = isEnglish
//        self.movieLength = movieLength
//    }
//    
//    required init(from decoder: Decoder) throws {
//        let container = try decoder.container(keyedBy: CodingKeys.self)
//        id = try container.decode(UUID.self, forKey: .id)
//        url = try container.decode(String.self, forKey: .url)
//        movieName = try container.decode(String.self, forKey: .movieName)
//        status = try container.decode(DownloadStatus.self, forKey: .status)
//        progress = try container.decode(Int.self, forKey: .progress)
//        filePath = try container.decodeIfPresent(URL.self, forKey: .filePath)
//        directory = try container.decode(URL.self, forKey: .directory)
//        timeSpend = try container.decode(TimeInterval.self, forKey: .timeSpend)
//        downloadedDate = try container.decode(Date.self, forKey: .downloadedDate)
//        isSelected = try container.decode(Bool.self, forKey: .isSelected)
//        lastSegment = try container.decode(Int.self, forKey: .lastSegment)
//        numberOfThreads = try container.decode(Int.self, forKey: .numberOfThreads)
//        isEnglish = try container.decode(Bool.self, forKey: .isEnglish)
//        movieLength = try container.decode(Int.self, forKey: .movieLength)
//    }
//    
//    func encode(to encoder: Encoder) throws {
//        var container = encoder.container(keyedBy: CodingKeys.self)
//        try container.encode(id, forKey: .id)
//        try container.encode(url, forKey: .url)
//        try container.encode(movieName, forKey: .movieName)
//        try container.encode(status, forKey: .status)
//        try container.encode(progress, forKey: .progress)
//        try container.encode(filePath, forKey: .filePath)
//        try container.encode(directory, forKey: .directory)
//        try container.encode(timeSpend, forKey: .timeSpend)
//        try container.encode(downloadedDate, forKey: .downloadedDate)
//        try container.encode(isSelected, forKey: .isSelected)
//        try container.encode(numberOfThreads, forKey: .numberOfThreads)
//        try container.encode(isEnglish, forKey: .isEnglish)
//        try container.encode(movieLength, forKey: .movieLength)
//    }
//}
