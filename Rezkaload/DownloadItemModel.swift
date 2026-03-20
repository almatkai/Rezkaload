//
//  DownloadItemModel.swift
//  Rezkaload
//
//  Created by Almat Kairatov on 03.08.2024.
//

import Foundation
import SwiftUI

class DownloadItem: ObservableObject, Codable {
    let id: UUID
    var url: String
    var movieName: String
    var numberOfThreads: Int
    var filePath: URL
    var movieLength: Int
    var currentSegment: Int = 1
    var language: Language
    
    @Published var status: DownloadStatus
    @Published var progress: Int
    @Published var isSelected: Bool
    @Published var fileExist: Bool = true
    
    var timeSpend: String
    var downloadedDate: Date
    
    enum CodingKeys: String, CodingKey {
        case id, url, movieName, status, progress, filePath, timeSpend, downloadedDate, isSelected, numberOfThreads, movieLength, currentSegment, language
    }
    
    enum DownloadStatus: String, Codable {
        case downloading = "Downloading"
        case completed = "Completed"
        case `continue` = "Continue"
        case failed = "Failed"
    }
    
    enum Language: String, Codable, CaseIterable {
        case ru = "Ru"
        case en = "Eng"
        case kaz = "Kz"
        case sp = "Sp"
    }
    
    init(url: String, movieName: String, status: DownloadStatus, progress: Int, filePath: URL, timeSpend: String, downloadedDate: Date = Date(), isSelected: Bool = false, numberOfThreads: Int, movieLength: Int, language: Language = .ru) {
        self.id = UUID()
        self.url = url
        self.movieName = movieName
        self.status = status
        self.progress = progress
        self.filePath = filePath
        self.timeSpend = timeSpend
        self.downloadedDate = downloadedDate
        self.isSelected = isSelected
        self.numberOfThreads = numberOfThreads
        self.movieLength = movieLength
        self.language = language
    }
    
    required init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        url = try container.decode(String.self, forKey: .url)
        movieName = try container.decode(String.self, forKey: .movieName)
        status = try container.decode(DownloadStatus.self, forKey: .status)
        progress = try container.decode(Int.self, forKey: .progress)
        filePath = try container.decodeIfPresent(URL.self, forKey: .filePath) ?? URL(fileURLWithPath: "")
        timeSpend = try container.decode(String.self, forKey: .timeSpend)
        downloadedDate = try container.decode(Date.self, forKey: .downloadedDate)
        isSelected = try container.decode(Bool.self, forKey: .isSelected)
        numberOfThreads = try container.decode(Int.self, forKey: .numberOfThreads)
        movieLength = try container.decode(Int.self, forKey: .movieLength)
        currentSegment = try container.decode(Int.self, forKey: .currentSegment)
        language = try container.decode(Language.self, forKey: .currentSegment)
        
    }
    
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(url, forKey: .url)
        try container.encode(movieName, forKey: .movieName)
        try container.encode(status, forKey: .status)
        try container.encode(progress, forKey: .progress)
        try container.encode(filePath, forKey: .filePath)
        try container.encode(timeSpend, forKey: .timeSpend)
        try container.encode(downloadedDate, forKey: .downloadedDate)
        try container.encode(isSelected, forKey: .isSelected)
        try container.encode(numberOfThreads, forKey: .numberOfThreads)
        try container.encode(movieLength, forKey: .movieLength)
        try container.encode(currentSegment, forKey: .currentSegment)
        try container.encode(language, forKey: .language)
    }
}
