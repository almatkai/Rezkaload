import Foundation

enum OutputFormat: String, Codable, CaseIterable, Sendable {
    case mp4, ts
    var label: String { self == .mp4 ? "MP4" : "MPEG-TS" }
}

/// Everything needed to start a job again after a pause or an app restart.
/// Voices and folders are stored by title: catalog ids and CDN tokens are not durable.
struct DownloadSpec: Codable, Hashable, Sendable {
    var pageURL: URL
    var title: String
    var year: String
    var folderTitles: [String]
    var voiceTitle: String?
    var qualityHeight: Int
    var format: OutputFormat = .mp4
    var subtitles = true
    var seriesFolders = true
    /// Download from this point of the video to its end; nil is the whole video.
    /// Once the file is published it holds the exact start of the first segment.
    var startTime: Double?
    /// Cover for the downloads list; older records find it on the page.
    var posterURL: URL?

    var displayName: String {
        ([title + (year.isEmpty ? "" : " (\(year))")] + folderTitles
         + [voiceTitle, qualityHeight > 0 ? "\(qualityHeight)p" : nil].compactMap { $0 })
            .joined(separator: " — ")
    }

    /// "S01E03" for a season/episode path, "E03" for an episode-only path.
    var episodeCode: String? {
        let numbers = folderTitles.map { HTML.first("(\\d+)", in: $0).flatMap { Int($0) } }
        guard !numbers.isEmpty, numbers.allSatisfy({ $0 != nil }) else { return nil }
        let values = numbers.compactMap { $0 }
        if values.count == 1 { return String(format: "E%02d", values[0]) }
        return String(format: "S%02dE%02d", values[values.count - 2], values[values.count - 1])
    }

    /// Subfolders below the chosen directory and the file name without extension,
    /// e.g. `Игра престолов/Сезон 01/S01E01`.
    var outputLocation: (folders: [String], name: String) {
        // A part never takes the whole video's name.
        let suffix = startTime.map { " — с " + PlaybackResume.clock($0).replacingOccurrences(of: ":", with: ".") } ?? ""
        guard seriesFolders, let code = episodeCode else { return ([], (displayName + suffix).safeFilename) }
        var folders = [title.safeFilename]
        if folderTitles.count >= 2, let season = HTML.first("(\\d+)", in: folderTitles[folderTitles.count - 2]).flatMap({ Int($0) }) {
            folders.append(String(format: "Сезон %02d", season))
        }
        return (folders, (code + suffix).safeFilename)
    }

    /// Finds the voice for this spec in a freshly loaded catalog.
    func voice(in catalog: MediaCatalog) throws -> CatalogNode? {
        guard catalog.directURL == nil else { return nil }
        var nodes = catalog.nodes
        for title in folderTitles {
            guard let folder = nodes.first(where: { $0.isFolder && $0.title == title }) else {
                throw MediaFailure("«\(title)» больше нет в плеере.")
            }
            nodes = folder.folder ?? []
        }
        let voices = nodes.filter { !$0.isFolder }
        guard let voice = voices.first(where: { $0.title == voiceTitle }) ?? (voiceTitle == nil ? voices.first : nil) else {
            throw MediaFailure("Озвучка «\(voiceTitle ?? "")» недоступна для этой серии.")
        }
        return voice
    }
}

struct ResumeState: Codable, Equatable, Sendable {
    /// Identifies the exact segment list; a different list restarts from zero.
    var fingerprint: String
    var segmentsDone: Int
    var bytesDone: Int64
    /// The selected segment range is part of the checkpoint, even when URLs match.
    var firstSegment: Int? = nil
}

struct DownloadProgress: Sendable {
    let segmentsDone: Int
    let segmentCount: Int
    let bytesDone: Int64
    let durationDone: Double
    let totalDuration: Double
    let resume: ResumeState
    var isInitial = false
    var fraction: Double { totalDuration > 0 ? min(1, durationDone / totalDuration) : 0 }
    /// Extrapolated from the average bitrate of the part already on disk.
    var estimatedBytes: Int64? {
        guard durationDone > 0, bytesDone > 0 else { return nil }
        return Int64(exactly: (Double(bytesDone) / durationDone * totalDuration).rounded(.up))
    }
}

struct TrackDownloadProgress: Sendable {
    enum Track: Sendable { case audio, video }
    let track: Track
    let checkpoint: DownloadProgress
    let completedAudio: DownloadProgress?
    let remainingVideoDuration: Double

    var bytesDone: Int64 { checkpoint.bytesDone + (completedAudio?.bytesDone ?? 0) }
    var fraction: Double {
        let done = checkpoint.durationDone + (completedAudio?.durationDone ?? 0)
        let total = checkpoint.totalDuration + (completedAudio?.totalDuration ?? 0) + remainingVideoDuration
        return total > 0 ? min(1, done / total) : 0
    }
    var estimatedBytes: Int64? {
        guard track == .video, let estimate = checkpoint.estimatedBytes else { return nil }
        let (sum, overflow) = estimate.addingReportingOverflow(completedAudio?.bytesDone ?? 0)
        return overflow ? nil : sum
    }
}

/// Speed over a sliding window, so a burst or a stall does not dominate.
struct TransferMeter: Sendable {
    private var samples: [(time: TimeInterval, bytes: Int64)] = []
    let window: TimeInterval

    init(window: TimeInterval = 15) { self.window = window }

    mutating func add(bytes: Int64, at time: TimeInterval) {
        samples.append((time, bytes))
        while let first = samples.first, samples.count > 2, time - first.time > window { samples.removeFirst() }
    }

    var speed: Double? {
        guard let first = samples.first, let last = samples.last, last.time - first.time >= 1, last.bytes >= first.bytes else { return nil }
        return Double(last.bytes - first.bytes) / (last.time - first.time)
    }

    func remainingSeconds(total: Int64?, done: Int64) -> Double? {
        guard let total, let speed, speed > 0 else { return nil }
        return Double(max(0, total - done)) / speed
    }
}

extension MediaPlaylist {
    /// Durations and file names only: query strings and path tokens change on refresh.
    var fingerprint: String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for segment in segments {
            for byte in "\(segment.url.lastPathComponent)|\(segment.duration);".utf8 {
                hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3
            }
        }
        return "\(segments.count)-\(String(hash, radix: 16))"
    }

    /// The segment playing at `time` and where it starts. Segments cannot be cut,
    /// so a download from `time` begins a few seconds earlier, at `start`.
    func segment(at time: Double) -> (index: Int, start: Double) {
        var start = 0.0
        for (index, segment) in segments.enumerated() {
            if time < start + segment.duration { return (index, start) }
            start += segment.duration
        }
        return (max(0, segments.count - 1), max(0, start - (segments.last?.duration ?? 0)))
    }
}

/// Paths to every folder that directly contains voices, e.g. [Сезон 1, Серия 3].
enum CatalogTree {
    static func episodePaths(_ nodes: [CatalogNode], prefix: [CatalogNode] = []) -> [[CatalogNode]] {
        var result: [[CatalogNode]] = []
        for node in nodes {
            guard let children = node.folder else { continue }
            if children.contains(where: { !$0.isFolder }) { result.append(prefix + [node]) }
            result += episodePaths(children, prefix: prefix + [node])
        }
        return result
    }
}

/// Playback bookmark decisions shared by the player and the downloads list.
enum PlaybackResume {
    /// Watching to this share of a known duration counts as finished.
    static let finishFraction = 0.95
    /// A bookmark this close to the start is not worth resuming.
    static let startThreshold: TimeInterval = 5

    /// nil when there is nothing to resume: never watched, only just started,
    /// or already watched to the end.
    static func position(saved: Double?, duration: Double?) -> Double? {
        guard let saved, saved.isFinite, saved > startThreshold else { return nil }
        if isFinished(position: saved, duration: duration) { return nil }
        return saved
    }

    /// Reached the end: the video counts as watched and the bookmark is dropped.
    static func isFinished(position: Double, duration: Double?) -> Bool {
        guard let duration, duration.isFinite, duration > 0 else { return false }
        return position >= duration * finishFraction
    }

    /// 1:02:03 or 42:05, matching the card duration style.
    static func clock(_ seconds: Double) -> String {
        let value = max(0, Int(seconds.rounded()))
        return value >= 3600 ? String(format: "%d:%02d:%02d", value / 3600, value / 60 % 60, value % 60)
            : String(format: "%02d:%02d", value / 60, value % 60)
    }
}

/// Stores and retrieves stream bookmarks in UserDefaults so that in-app
/// streaming can resume where the user left off even without downloading.
enum StreamResumeStore {
    private static let keyPrefix = "rezkaload_stream_bookmark_"

    static func position(for id: String, duration: Double?, defaults: UserDefaults = .standard) -> Double? {
        let key = keyPrefix + id
        guard let dict = defaults.dictionary(forKey: key),
              let pos = dict["pos"] as? Double else { return nil }
        let dur = (dict["dur"] as? Double) ?? duration
        return PlaybackResume.position(saved: pos, duration: dur)
    }

    static func save(for id: String, position: Double, duration: Double?, defaults: UserDefaults = .standard) {
        guard position.isFinite, position > 0 else { return }
        let key = keyPrefix + id
        var dict: [String: Any] = ["pos": position, "updated": Date().timeIntervalSince1970]
        if let duration, duration.isFinite, duration > 0 {
            dict["dur"] = duration
        }
        defaults.set(dict, forKey: key)
    }

    static func clear(for id: String, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: keyPrefix + id)
    }
}

/// Latest validated checkpoints live outside the observable history between flushes.
struct DownloadCheckpointBuffer {
    private(set) var pending: [UUID: ResumeState] = [:]
    mutating func record(_ id: UUID, resume: ResumeState, persisted: ResumeState?, validated: Bool = false) -> Bool {
        let previous = pending[id] ?? persisted
        guard validated || previous?.fingerprint != resume.fingerprint || previous?.firstSegment != resume.firstSegment ||
              resume.segmentsDone >= (previous?.segmentsDone ?? 0) else { return false }
        pending[id] = resume
        return true
    }
    mutating func take(_ id: UUID) -> ResumeState? { pending.removeValue(forKey: id) }
    mutating func takeAll() -> [UUID: ResumeState] {
        defer { pending.removeAll() }
        return pending
    }
}

/// A fixed trailing deadline coalesces continuous changes without starving writes.
struct HistoryWriteSchedule {
    private(set) var deadline: Double?
    mutating func changed(now: Double) { if deadline == nil { deadline = now + 1 } }
    mutating func take(now: Double, force: Bool = false) -> Bool {
        guard let deadline, force || now >= deadline else { return false }
        self.deadline = nil
        return true
    }
}
