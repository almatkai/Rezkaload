import Foundation

/// A card page with no supported player: what the page calls the film, so it can be
/// looked up on a site that has the player.
struct PlayerlessPage: LocalizedError, Sendable, Equatable {
    /// What looking the film up on the search site found.
    enum Elsewhere: Sendable, Equatable {
        case notFound(String)
        case alsoWithoutPlayer(String)
    }

    let title: String
    let year: String
    /// The site put a "removed at the right holder's request" banner in the player's place.
    var removed: Bool
    var elsewhere: Elsewhere?
    /// Other names the card gives the film (its og:title, its schema name).
    var otherNames: [String] = []
    /// The foreign name, such as "Spider-Man: Brand New Day".
    var originalTitle: String = ""

    init(title: String, year: String, removed: Bool, elsewhere: Elsewhere? = nil,
         otherNames: [String] = [], originalTitle: String = "") {
        self.title = title; self.year = year; self.removed = removed; self.elsewhere = elsewhere
        self.otherNames = otherNames; self.originalTitle = originalTitle
    }

    /// Each name of "Name / Other name", then the card's other names: at most four.
    var titles: [String] {
        var names: [String] = []
        for name in title.components(separatedBy: " / ") + otherNames {
            let name = name.trimmingCharacters(in: .whitespaces)
            if !name.isEmpty, !names.contains(name) { names.append(name) }
        }
        return Array(names.prefix(4))
    }

    func lookedUp(_ outcome: Elsewhere) -> PlayerlessPage {
        PlayerlessPage(title: title, year: year, removed: removed, elsewhere: outcome,
                       otherNames: otherNames, originalTitle: originalTitle)
    }

    var errorDescription: String? {
        let film = "«\(title)»" + (year.isEmpty ? "" : " (\(year))")
        let reason = removed ? "Сайт убрал это видео по просьбе правообладателя." : "На странице не найден поддерживаемый плеер."
        switch elsewhere {
        case nil: return reason + " Вставьте карточку фильма/сериала с HDrezka или прямую ссылку .m3u8."
        case .notFound(let host): return reason + " На \(host) \(film) тоже не нашёлся. Попробуйте найти его по названию."
        case .alsoWithoutPlayer(let host): return reason + " На \(host) \(film) есть, но тоже без видео: смотреть его сейчас негде."
        }
    }
}

struct MediaFailure: LocalizedError, Sendable {
    let message: String
    let preventsContinuation: Bool
    var errorDescription: String? { message }
    init(_ message: String, preventsContinuation: Bool = false) {
        self.message = message; self.preventsContinuation = preventsContinuation
    }
}

struct CatalogNode: Codable, Identifiable, Sendable {
    let id: String
    var title: String
    var title2: String?
    var folder: [CatalogNode]?
    let data: String?
    var isFolder: Bool { folder != nil }
}

struct MediaCatalog: Sendable {
    let pageURL: URL
    let embedURL: URL?
    let title: String
    let originalTitle: String
    let year: String
    let posterURL: URL?
    let description: String
    let nodes: [CatalogNode]
    let directURL: URL?
    /// The playerless card this one was found for, when the link pointed elsewhere.
    var foundFor: URL? = nil
}

struct VideoQuality: Identifiable, Hashable, Sendable {
    let url: URL
    let width: Int
    let height: Int
    let bandwidth: Int
    var audioURL: URL? = nil
    var id: String { url.absoluteString }
    var label: String { height > 0 ? "\(height)p" : "Исходное качество" }
}

struct PlaybackSource: Sendable {
    let qualities: [VideoQuality]
    let duration: Double?
    let referer: URL
    var subtitles: [SubtitleTrack] = []

    /// The exact height, else the closest lower one, else the lowest higher one.
    /// A season download keeps going when one episode lacks the chosen quality.
    func quality(closestTo height: Int) -> VideoQuality? {
        qualities.first { $0.height == height }
            ?? qualities.filter { $0.height < height }.max { $0.height < $1.height }
            ?? qualities.min { $0.height < $1.height }
    }
}

struct MediaSegment: Sendable {
    let url: URL
    let duration: Double
}

struct MediaPlaylist: Sendable {
    let segments: [MediaSegment]
    var duration: Double { segments.reduce(0) { $0 + $1.duration } }
}

/// Streaming playback descriptor: can be played directly in-app via AVPlayer
/// without downloading files or writing anything to disk.
struct StreamItem: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let title: String
    let url: URL
    let referer: URL?
    let duration: Double?
    let qualityHeight: Int?
    let subtitles: [SubtitleTrack]
    let audioURL: URL?
    let audioTitle: String?
    let qualityWidth: Int?
    let bandwidth: Int?

    init(id: String, title: String, url: URL, referer: URL? = nil, duration: Double? = nil,
         qualityHeight: Int? = nil, subtitles: [SubtitleTrack] = [], audioURL: URL? = nil,
         audioTitle: String? = nil, qualityWidth: Int? = nil, bandwidth: Int? = nil) {
        self.id = id
        self.title = title
        self.url = url
        self.referer = referer
        self.duration = duration
        self.qualityHeight = qualityHeight
        self.subtitles = subtitles
        self.audioURL = audioURL
        self.audioTitle = audioTitle
        self.qualityWidth = qualityWidth
        self.bandwidth = bandwidth
    }

    init(id: String, title: String, quality: VideoQuality, source: PlaybackSource, voiceTitle: String?, duration: Double? = nil) {
        self.init(id: id, title: title, url: quality.url, referer: source.referer, duration: duration ?? source.duration,
                  qualityHeight: quality.height, subtitles: source.subtitles, audioURL: quality.audioURL,
                  audioTitle: voiceTitle, qualityWidth: quality.width, bandwidth: quality.bandwidth)
    }

    /// Headers required by HLS servers (such as Cinemar / Rezka CDN)
    /// to authenticate and allow stream playlist and segment requests.
    var httpHeaders: [String: String] {
        var headers: [String: String] = [
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_4) AppleWebKit/605.1.15 Safari/605.1.15"
        ]
        if let referer {
            headers["Referer"] = referer.absoluteString
        }
        return headers
    }
}

// Value semantics keep UI/persistence mutations on the main actor. Optional new
// fields allow existing v2 histories to decode without losing completed downloads.
struct DownloadItem: Identifiable, Codable {
    let id: UUID
    var url: String
    var movieName: String
    var status: DownloadStatus
    var progress: Int
    var filePath: URL?
    var directory: String
    var timeSpend: String
    var downloadedDate: Date
    var isSelected: Bool
    var errorMessage: String?
    var directoryBookmark: Data?
    // Queue/resume state. A record without a spec (v2 history) cannot be restarted.
    var spec: DownloadSpec?
    var resume: ResumeState?
    var audioResume: ResumeState?
    var queuePosition: Double?
    var stage: String?
    var bytesDone: Int64?
    var estimatedBytes: Int64?
    var speed: Double?
    var remainingSeconds: Double?
    var note: String?
    var watched: Bool?
    // Optional for backward-compatible decoding of earlier histories.
    var parallelism: Int?
    var recovery: DownloadRecovery?
    // In-app player: where the user stopped and the file duration once known.
    // Optional so older histories decode without losing completed downloads.
    var playbackPosition: Double?
    var playbackDuration: Double?
    var streamURL: URL?
    var streamReferer: URL?
    var streamAudioURL: URL?

    enum DownloadStatus: String, Codable {
        case queued = "Queued"
        case downloading = "Downloading"
        case paused = "Paused"
        case completed = "Completed"
        case failed = "Failed"
        case cancelled = "Cancelled"
        case streamed = "Streamed"
        var label: String {
            switch self {
            case .queued: return "В очереди"
            case .downloading: return "Загрузка"
            case .paused: return "Пауза"
            case .completed: return "Готово"
            case .failed: return "Ошибка"
            case .cancelled: return "Отменено"
            case .streamed: return "Онлайн-просмотр"
            }
        }
        var isActive: Bool { self == .queued || self == .downloading || self == .paused }
    }

    enum DownloadRecovery: String, Codable { case restartRequired, unavailable }

    enum DisplayState: Equatable {
        case downloaded, downloading, queued, paused, stopped, retryableError, unavailable, restartRequired, streamed
        var label: String {
            switch self {
            case .downloaded: return "Скачано"
            case .downloading: return "В процессе"
            case .queued: return "В очереди"
            case .paused: return "На паузе"
            case .stopped: return "Остановлено"
            case .retryableError: return "Ошибка — можно повторить"
            case .unavailable: return "Невозможно продолжить"
            case .restartRequired: return "Нужно скачать заново"
            case .streamed: return "Онлайн-просмотр"
            }
        }
        var symbol: String {
            switch self {
            case .downloaded: return "checkmark.circle.fill"
            case .downloading: return "arrow.down.circle.fill"
            case .queued: return "clock.fill"
            case .paused: return "pause.circle.fill"
            case .stopped: return "stop.circle.fill"
            case .retryableError: return "exclamationmark.triangle.fill"
            case .unavailable: return "xmark.octagon.fill"
            case .restartRequired: return "arrow.clockwise.circle.fill"
            case .streamed: return "play.circle.fill"
            }
        }
    }

    var displayState: DisplayState {
        if status == .downloading { return .downloading }
        if status == .completed, filePath != nil { return .downloaded }
        if status == .streamed { return .streamed }
        if recovery == .unavailable || spec == nil { return .unavailable }
        if recovery == .restartRequired || (status == .completed && filePath == nil) { return .restartRequired }
        switch status {
        case .completed: return .downloaded
        case .downloading: return .downloading
        case .queued: return .queued
        case .paused: return .paused
        case .cancelled: return .stopped
        case .failed: return .retryableError
        case .streamed: return .streamed
        }
    }

    /// Hidden partial beside the destination: a same-volume atomic move, and a
    /// stable name so a paused or interrupted job finds its data again.
    var partialName: String { ".rezkaload-\(id.uuidString).partial" }
    var audioPartialName: String { partialName + ".audio" }

    init(spec: DownloadSpec, directoryURL: URL, position: Double) {
        self.init(url: spec.pageURL.absoluteString, movieName: spec.displayName, directoryURL: directoryURL)
        self.spec = spec
        status = .queued
        queuePosition = position
    }

    init(streamSpec: DownloadSpec, streamURL: URL?, referer: URL?, directoryURL: URL?) {
        id = UUID()
        self.url = streamSpec.pageURL.absoluteString
        self.movieName = streamSpec.displayName
        self.directory = directoryURL?.path ?? ""
        self.status = .streamed
        self.progress = 0
        self.filePath = nil
        self.timeSpend = ""
        self.downloadedDate = Date()
        self.isSelected = false
        self.errorMessage = nil
        self.playbackPosition = nil
        self.playbackDuration = nil
        self.spec = streamSpec
        self.streamURL = streamURL
        self.streamReferer = referer
        if let directoryURL {
            self.directoryBookmark = try? directoryURL.bookmarkData(options: .withSecurityScope,
                                                                  includingResourceValuesForKeys: nil, relativeTo: nil)
        }
    }

    init(url: String, movieName: String, directoryURL: URL) {
        id = UUID(); self.url = url; self.movieName = movieName; directory = directoryURL.path
        status = .downloading; progress = 0; filePath = nil; timeSpend = ""
        downloadedDate = Date(); isSelected = false; errorMessage = nil
        playbackPosition = nil; playbackDuration = nil
        directoryBookmark = try? directoryURL.bookmarkData(options: .withSecurityScope,
                                                          includingResourceValuesForKeys: nil, relativeTo: nil)
    }
}

extension String {
    var safeFilename: String {
        let forbidden = CharacterSet(charactersIn: "/\\:\n\r\t\0").union(.controlCharacters)
        let clean = components(separatedBy: forbidden).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Leave room for extension and a collision suffix on common filesystems.
        var shortened = ""
        for character in clean {
            guard shortened.utf8.count + String(character).utf8.count <= 220 else { break }
            shortened.append(character)
        }
        return shortened.isEmpty || shortened == "." || shortened == ".." ? "Видео" : shortened
    }
}
