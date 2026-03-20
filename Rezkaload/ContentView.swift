//
//  ContentView.swift
//  Rezkaload
//
//  Created by Almat Kairatov on 25.07.2024.
//

import SwiftUI
import AppKit
import Cocoa

struct ContentView: View {
    
    @ObservedObject var directoryVM: DirectoryViewModel
    @ObservedObject var downloadVM: DownloadViewModel
    @State private var url = ""
    @State private var movieName = ""
    @State private var movieLength: Double = 0.0
    @State var numberOfThreads = 8.0
    @State var selectMode = false
    
    var body: some View {
        VStack {
            TextEditor(text: $url)
                .frame(maxHeight: 50)
                .padding(4)
                .font(.system(size: 12, weight: .regular, design: .default))
                .foregroundColor(Color.white)
                .background(Color.black.opacity(0.8))
                .cornerRadius(8)
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.gray, lineWidth: 1)
                )
                .scrollIndicators(.never)
            
            TextField("Enter movie name", text: $movieName)
                .padding(4)
                .font(.system(size: 14, weight: .regular, design: .default))
                .foregroundColor(Color.white)
                .cornerRadius(8)
            
            Text("Selected Directory: \(directoryVM.directory?.path ?? "None")")
            
            HStack {
                Button(action: {
                    directoryVM.chooseDirectory { success in
                        if success {
                            print("Directory chosen successfully")
                        }
                    }
                }){
                    Image(systemName: "folder")
                        .foregroundColor(.white)
                        .cornerRadius(10)
                }
                
                Slider(value: $numberOfThreads, in: 2...36, step: 2, onEditingChanged: {_ in})
                    .help("Number of Threads: \(Int(numberOfThreads)). 8 is optimal")
                
                Text(String(Int(numberOfThreads)))
                
                Picker(selection: $downloadVM.language, content: {
                    ForEach(DownloadItem.Language.allCases, id: \.self) { language in
                        Text(language.rawValue)
                    }
                }, label: {})
                .help("Choose language of the movie")
                .frame(width: 60)
                
                Button(action: {
                    if let directory = directoryVM.directory, !url.isEmpty, !movieName.isEmpty {
                        downloadVM.createDownloadItemAndDownload(url: url, movieName: movieName, directory: directory, numberOfThreads: Int(numberOfThreads), movieLength: Int(movieLength * 60))
                        url = ""
                        movieName = ""
                        movieLength = 0.0
                    }
                }) {
                    Image(systemName: "square.and.arrow.down")
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 18, height: 18)
                }
                .disabled(downloadButtonDisabled())
            }
            
            Slider(value: $movieLength,
                   in: 0...240,
                   onEditingChanged: {_ in},
                   minimumValueLabel: Text(secondToMinutesConverter()),
                   maximumValueLabel: {Text("")}(),
                   label: { Text("Movie Length") })
            
            List {
                VStack {
                    
                }.frame(maxWidth: .infinity)
                    .frame(height: 10)
                if downloadVM.downloadHistory.isEmpty {
                    Text("No downloads yet")
                        .frame(maxWidth: .infinity)
                        .frame(height: 100)
                } else {
                    ForEach(downloadVM.downloadHistory.indices, id: \.self) { index in
                        ListElement(index: index, downloadVM: downloadVM, selectMode: $selectMode)
                    }
                }
            }
            .frame(minHeight: 250, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay {
                VStack {
                    HStack {
                        Spacer()
                        if selectMode {
                            Button(action: {
                                downloadVM.downloadHistory.compactMap {
                                    if $0.isSelected {
                                        downloadVM.removeDownloadItem($0)
                                    }
                                }
                            }){
                                Text("Delete")
                                    .frame(height: 20)
                                    .padding(.horizontal, 4)
                            }
                            .buttonStyle(PlainButtonStyle())
                            .background(Color(.button).opacity(0.8))
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                            
                            Button(action: {
                                downloadVM.downloadHistory.compactMap {
                                    if $0.isSelected {
                                        downloadVM.removeDownloadItemAndData($0)
                                    }
                                }
                            }){
                                Text("Delete with Data")
                                    .frame(height: 20)
                                    .padding(.horizontal, 4)
                            }
                            .buttonStyle(PlainButtonStyle())
                            .background(Color(.button).opacity(0.8))
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                        }
                        Button(action: {
                            withAnimation{
                                downloadVM.downloadHistory.forEach { item in
                                    item.isSelected = false
                                }
                                selectMode.toggle()
                            }
                        }){
                            Text(selectMode ? "Deselect" : "Select")
                                .frame(minWidth: 80)
                                .frame(height: 20)
                                .padding(.horizontal, 4)
                        }
                        .buttonStyle(PlainButtonStyle())
                        .background(Color(.button).opacity(0.8))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                    .padding(.trailing, 16)
                    .padding(.vertical, 6)
                    
                    Spacer()
                    
                }
            }
            HStack {
                Spacer()
                Text("Cache: \(downloadVM.cacheSize)")
                Button(action: {
                    downloadVM.cleanUpTemporaryFiles()
                }){
                    HStack {
                        Text("Clear Cache")
                        HelpLink(action: {
                            downloadVM.showClaerCachePopOver = true
                        })
                    }
                }
                .disabled(disableClearCache())
                .popover(isPresented: $downloadVM.showClaerCachePopOver) {
                    Text("This button will delete all temporary files. Sometimes temporary files are not deleted properly, by deleting temporary files you lose chance to continue failed downloads.")
                        .padding(8)
                        .frame(width: 200)
                }
                Button(action: {
                    downloadVM.removeAllDownloadItems()
                }){
                    Text("Clear History")
                }
            }
        }
        .padding()
        .alert(isPresented: $downloadVM.showAlert) {
            Alert(title: Text(downloadVM.alertTitle), message: Text(downloadVM.alertMessage), dismissButton: .default(Text("OK")))
        }
        .onAppear {
            Task {
                await downloadVM.askNotificationPermission()
            }
            downloadVM.updateAllItems(to: .continue)
            downloadVM.findCachedDataSize()
        }
        .onDisappear {
            directoryVM.stopAccessingDirectory()
            downloadVM.downloadHistory.forEach {
                if $0.status == .downloading {
                    downloadVM.removeDownloadItemAndData($0)
                }
            }
        }
        .frame(minWidth: 500, minHeight: 500)
    }
    
    private func downloadButtonDisabled() -> Bool {
        if let directory = directoryVM.directory, !url.isEmpty, !movieName.isEmpty {
            return false
        }
        return true
    }
    
    private func secondToMinutesConverter() -> String {
        let movieLength: Int = Int(movieLength)
        let minute = movieLength / 60
        let second = movieLength % 60
        return "\(minute):\(second > 9 ? "" : "0")\(second)"
    }
    
    private func disableClearCache() -> Bool {
        for item in downloadVM.downloadHistory {
            if item.status == .downloading {
                return true
            }
        }
        return false
    }
}

struct ListElement: View {
    
    let index: Int
    @ObservedObject var downloadVM: DownloadViewModel
    @Binding var selectMode: Bool
    
    var body: some View {
        if index < downloadVM.downloadHistory.count {
            let item = downloadVM.downloadHistory[index]
            HStack {
                if selectMode {
                    Toggle(isOn: $downloadVM.downloadHistory[index].isSelected) {
                        Text("")
                    }
                }
                VStack(alignment: .leading) {
                    Text(item.movieName)
                        .font(.headline)
                    Text(item.filePath.path)
                        .font(.caption)
                        .lineLimit(1)
                }
                Spacer()
                VStack {
                    switch downloadVM.downloadHistory[index].status {
                    case .downloading:
                        Text(item.status.rawValue)
                        if item.progress > 0, item.progress <= 100{
                            Text("\(downloadVM.downloadHistory[index].progress)%")
                        }
                    case .completed:
                        Text(item.timeSpend)
                        if item.fileExist {
                            Button("See in Finder") {
                                downloadVM.openInFinder(downloadVM.downloadHistory[index].filePath, index: index)
                            }.disabled(!item.fileExist)
                        }
                    case .continue:
                        Button(action: {
                            let tempDirectory = FileManager.default.temporaryDirectory
                            let tempFileURL = tempDirectory.appendingPathComponent("\(downloadVM.downloadHistory[index].language == .ru ? "" : "[\(downloadVM.downloadHistory[index].language.rawValue)] ")\(downloadVM.downloadHistory[index].movieName).ts")
                            if FileManager.default.fileExists(atPath: tempFileURL.path) {
                                downloadVM.downloadVideo(downloadItem: downloadVM.downloadHistory[index])
                            } else {
                                downloadVM.downloadHistory[index].status = .failed
                                withAnimation {
                                    downloadVM.downloadHistory = downloadVM.downloadHistory
                                }
                            }
                        }){
                            Text("Download aborted, continue")
                        }
                    case .failed:
                        Text("Download failed")
                    }
                }
            }
            .contextMenu {
                Button("Delete from the list", role: .destructive) {
                    if downloadVM.downloadHistory[index].status == .downloading {
                        downloadVM.downloadHistory[index].status = .failed
                    } else {
                        print("We go here")
                        downloadVM.removeDownloadItem(item)
                    }
                }
                Button("Delete movie file", role: .destructive) {
                    if downloadVM.downloadHistory[index].status == .downloading {
                        downloadVM.downloadHistory[index].status = .failed
                    } else {
                        downloadVM.removeFile(at: item.filePath)
                        downloadVM.downloadHistory[index].fileExist = false
                        downloadVM.downloadHistory = downloadVM.downloadHistory
                    }
                }
                Button("Delete with the Data", role: .destructive) {
                    if downloadVM.downloadHistory[index].status == .downloading {
                        downloadVM.downloadHistory[index].status = .failed
                    } else {
                        downloadVM.removeDownloadItemAndData(item)
                    }
                }
                
                Button("Delete All", role: .destructive) {
                    downloadVM.removeAllDownloadItems()
                }
                
                Button("Delete All with the Data", role: .destructive) {
                    downloadVM.removeAllDownloadItemsAndData()
                }
            }
        }
    }
}
