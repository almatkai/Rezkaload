import Foundation
import SwiftUI

struct FolderChoice: Identifiable {
    let depth: Int
    let nodes: [CatalogNode]
    let selection: String
    var id: Int { depth }
    var label: String { depth == 0 ? "Сезон" : depth == 1 ? "Серия" : "Группа" }
}

/// One downloadable episode for the batch sheet.
struct EpisodeOption: Identifiable {
    let path: [CatalogNode]
    let voiceTitles: [String]
    var id: String { path.map(\.id).joined(separator: "/") }
    var group: String { path.dropLast().map(\.title).joined(separator: " · ") }
    var title: String { path.last?.title ?? "" }
}

@MainActor
final class MediaViewModel: ObservableObject {
    @Published var link = ""
    @Published private(set) var searchResults: [SearchResult]?
    @Published private(set) var isSearching = false
    @Published private(set) var catalog: MediaCatalog?
    @Published private(set) var source: PlaybackSource?
    @Published private(set) var isLoading = false
    @Published private(set) var isResolving = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var folderIDs: [String] = []
    @Published private(set) var voiceID = ""
    @Published var qualityID = ""
    private let provider = CinemarProvider(browser: { url in try await BrowserPage.load(url) })
    private var loadTask: Task<Void, Never>?
    private var sourceTask: Task<Void, Never>?
    private var loadID = UUID()
    private var sourceID = UUID()
    private var preferredHeight: Int?
    private var searchTask: Task<Void, Never>?

    /// Search runs on the site of the last opened card (mirrors change often).
    var site: URL {
        UserDefaults.standard.string(forKey: "siteURL").flatMap { try? HTTPClient.webURL($0) }
            ?? URL(string: "https://lv.hdrezka.inc")!
    }

    init() {
        let args = ProcessInfo.processInfo.arguments
        if let index = args.firstIndex(of: "--media-url"), args.indices.contains(index + 1) {
            link = args[index + 1]
        } else { link = UserDefaults.standard.string(forKey: "lastMediaURL") ?? "" }
    }

    var folderChoices: [FolderChoice] {
        var nodes = catalog?.nodes ?? []
        var choices: [FolderChoice] = []
        for (depth, id) in folderIDs.enumerated() {
            let folders = nodes.filter(\.isFolder)
            guard let selected = folders.first(where: { $0.id == id }) else { break }
            choices.append(FolderChoice(depth: depth, nodes: folders, selection: id))
            nodes = selected.folder ?? []
        }
        return choices
    }

    var voices: [CatalogNode] {
        var nodes = catalog?.nodes ?? []
        for id in folderIDs {
            nodes = nodes.first(where: { $0.id == id })?.folder ?? []
        }
        return nodes.filter { !$0.isFolder }
    }

    var selectedVoice: CatalogNode? { voices.first { $0.id == voiceID } }
    var selectedQuality: VideoQuality? { source?.qualities.first { $0.id == qualityID } }

    /// The current selection as a durable job description.
    var spec: DownloadSpec? {
        guard let catalog, source != nil, !isLoading, !isResolving, let quality = selectedQuality,
              catalog.directURL != nil || selectedVoice != nil else { return nil }
        return spec(catalog: catalog, folderTitles: folderChoices.compactMap { choice in
            choice.nodes.first { $0.id == choice.selection }?.title
        }, voiceTitle: selectedVoice?.title, height: quality.height)
    }

    /// Current stream title for display in the player window.
    var streamTitle: String {
        guard let catalog else { return "Видео" }
        var parts: [String] = [catalog.title + (catalog.year.isEmpty ? "" : " (\(catalog.year))")]
        let folders = folderChoices.compactMap { choice in
            choice.nodes.first { $0.id == choice.selection }?.title
        }
        parts += folders
        if let voice = selectedVoice?.title, !voice.isEmpty {
            parts.append(voice)
        }
        if let quality = selectedQuality {
            parts.append(quality.label)
        }
        return parts.joined(separator: " — ")
    }

    /// Streamable item ready for in-app AVPlayer streaming without downloading.
    var streamItem: StreamItem? {
        guard let catalog, let source, !isLoading, !isResolving,
              let quality = selectedQuality,
              catalog.directURL != nil || selectedVoice != nil else { return nil }
        let id = streamID(catalog: catalog, quality: quality)
        return StreamItem(
            id: id,
            title: streamTitle,
            url: quality.url,
            referer: source.referer,
            duration: source.duration,
            qualityHeight: quality.height,
            subtitles: source.subtitles
        )
    }

    private func streamID(catalog: MediaCatalog, quality: VideoQuality) -> String {
        let folderPart = folderIDs.joined(separator: "/")
        let voicePart = selectedVoice?.id ?? selectedVoice?.title ?? ""
        return "\(catalog.pageURL.absoluteString)#\(folderPart)#\(voicePart)#\(quality.height)"
    }

    private func spec(catalog: MediaCatalog, folderTitles: [String], voiceTitle: String?, height: Int) -> DownloadSpec {
        DownloadSpec(pageURL: catalog.pageURL, title: catalog.title, year: catalog.year,
                     folderTitles: folderTitles, voiceTitle: voiceTitle, qualityHeight: height, posterURL: catalog.posterURL)
    }

    var episodes: [EpisodeOption] {
        CatalogTree.episodePaths(catalog?.nodes ?? []).map { path in
            EpisodeOption(path: path, voiceTitles: (path.last?.folder ?? []).filter { !$0.isFolder }.map(\.title))
        }
    }

    /// Voice titles in catalog order, for choosing one voice for many episodes.
    var allVoiceTitles: [String] {
        var seen = Set<String>()
        return episodes.flatMap(\.voiceTitles).filter { seen.insert($0).inserted }
    }

    func specs(for episodes: [EpisodeOption], voiceTitle: String, height: Int) -> [DownloadSpec] {
        guard let catalog else { return [] }
        return episodes.filter { $0.voiceTitles.contains(voiceTitle) }.map {
            spec(catalog: catalog, folderTitles: $0.path.map(\.title), voiceTitle: voiceTitle, height: height)
        }
    }

    /// A link opens the card; anything else searches the site.
    func submit() {
        let input = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return }
        let lowered = input.lowercased()
        if lowered.hasPrefix("http://") || lowered.hasPrefix("https://") { load() } else { search(input) }
    }

    func search(_ query: String) {
        searchTask?.cancel()
        loadTask?.cancel(); sourceTask?.cancel()
        loadID = UUID(); sourceID = UUID()
        catalog = nil; source = nil; errorMessage = nil; isLoading = false; isResolving = false
        searchResults = nil
        isSearching = true
        let site = site
        searchTask = Task {
            defer { if !Task.isCancelled { isSearching = false } }
            do {
                let results = try await provider.search(query, site: site)
                try Task.checkCancellation()
                searchResults = results
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = "Поиск не удался: \(error.localizedDescription)"
            }
        }
    }

    func open(_ result: SearchResult) {
        link = result.url.absoluteString
        load(keepingResults: true)
    }

    /// Dismiss the preview without touching queued downloads or their catalogs.
    func closePreview() {
        searchTask?.cancel(); loadTask?.cancel(); sourceTask?.cancel()
        loadID = UUID(); sourceID = UUID()
        catalog = nil; source = nil; searchResults = nil; errorMessage = nil
        isLoading = false; isResolving = false; isSearching = false
        folderIDs = []; voiceID = ""; qualityID = ""
    }

    func backToResults() {
        loadTask?.cancel(); sourceTask?.cancel()
        loadID = UUID(); sourceID = UUID()
        catalog = nil; source = nil; errorMessage = nil; isLoading = false; isResolving = false
    }

    func load(keepingResults: Bool = false) {
        searchTask?.cancel(); isSearching = false
        if !keepingResults { searchResults = nil }
        loadTask?.cancel()
        sourceTask?.cancel()
        loadID = UUID()
        sourceID = UUID()
        let token = loadID
        catalog = nil; source = nil; errorMessage = nil
        folderIDs = []; voiceID = ""; qualityID = ""
        isLoading = true; isResolving = false
        let input = link.trimmingCharacters(in: .whitespacesAndNewlines)
        loadTask = Task {
            defer { if token == loadID { isLoading = false } }
            do {
                let url = try HTTPClient.webURL(input)
                let result = try await provider.catalog(at: url, fallbackSite: site)
                try Task.checkCancellation()
                guard token == loadID else { return }
                catalog = result
                UserDefaults.standard.set(input, forKey: "lastMediaURL")
                if result.directURL == nil, let host = result.pageURL.host, let scheme = result.pageURL.scheme {
                    UserDefaults.standard.set("\(scheme)://\(host)", forKey: "siteURL")
                }
                resetSelection()
                resolve()
            } catch {
                guard token == loadID, !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
            }
        }
    }

    func selectFolder(_ id: String, depth: Int) {
        guard folderIDs.indices.contains(depth), folderIDs[depth] != id else { return }
        let previousTitle = selectedVoice?.title
        folderIDs = Array(folderIDs.prefix(depth)) + [id]
        resetSelection(preferredVoice: previousTitle)
        resolve()
    }

    func selectVoice(_ id: String) {
        guard voiceID != id, voices.contains(where: { $0.id == id }) else { return }
        voiceID = id
        resolve()
    }

    func selectQuality(_ id: String) {
        qualityID = id
        preferredHeight = source?.qualities.first { $0.id == id }?.height
    }

    private func resetSelection(preferredVoice: String? = nil) {
        var nodes = catalog?.nodes ?? []
        var path: [String] = []
        var depth = 0
        while let firstFolder = nodes.first(where: \.isFolder) {
            let remembered = folderIDs.indices.contains(depth) ? folderIDs[depth] : ""
            let chosen = nodes.first { $0.isFolder && $0.id == remembered } ?? firstFolder
            path.append(chosen.id)
            nodes = chosen.folder ?? []
            depth += 1
        }
        folderIDs = path
        voiceID = nodes.first { $0.title == preferredVoice }?.id ?? nodes.first?.id ?? ""
    }

    func resolve() {
        sourceTask?.cancel()
        sourceID = UUID()
        let token = sourceID
        source = nil; qualityID = ""; errorMessage = nil
        guard let catalog else { return }
        let voice = selectedVoice
        isResolving = true
        sourceTask = Task {
            defer { if token == sourceID { isResolving = false } }
            do {
                let result = try await provider.source(catalog: catalog, voice: voice)
                try Task.checkCancellation()
                guard token == sourceID else { return }
                source = result
                qualityID = result.qualities.first { $0.height == preferredHeight }?.id
                    ?? result.qualities.first?.id ?? ""
            } catch {
                guard token == sourceID, !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
            }
        }
    }
}
