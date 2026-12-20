import Foundation

enum HLSParser {
    private static func lines(_ text: String) throws -> [String] {
        let lines = text.replacingOccurrences(of: "\u{FEFF}", with: "")
            .components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard lines.first == "#EXTM3U" else { throw MediaFailure("Сервер не вернул HLS-плейлист.") }
        return lines
    }

    static func attributes(_ line: String) -> [String: String] {
        let body = line.split(separator: ":", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
        var values: [String: String] = [:]
        for match in HTML.matches("([A-Z0-9-]+)=(\"[^\"]*\"|[^,]*)", in: body) {
            values[match[1]] = match[2].trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        }
        return values
    }

    static func qualities(_ text: String, url: URL, audioOrder: Int? = nil) throws -> [VideoQuality] {
        let content = try lines(text)
        let hasVariants = content.contains { $0.hasPrefix("#EXT-X-STREAM-INF:") }
        if !hasVariants, audioOrder == nil {
            _ = try media(text, url: url)
            return [VideoQuality(url: url, width: 0, height: 0, bandwidth: 0)]
        }
        var selectedAudio: (group: String, url: URL)?
        if let audioOrder {
            let renditions = content.filter { $0.hasPrefix("#EXT-X-MEDIA:") }.map(attributes)
                .filter { $0["TYPE"] == "AUDIO" }
            guard let group = renditions.first?["GROUP-ID"],
                  let rendition = renditions.first(where: { attributes in
                      let number = attributes["NAME"].flatMap { HTML.first("([0-9]+)$", in: $0) }.flatMap(Int.init)
                      return attributes["GROUP-ID"] == group && number == audioOrder
                  }), let uri = rendition["URI"], !uri.isEmpty else {
                throw MediaFailure("В плейлисте не найдена выбранная озвучка.")
            }
            selectedAudio = (group, try HTTPClient.webURL(uri, relativeTo: url))
        }
        var pending: [String: String]?
        var result: [VideoQuality] = []
        for line in content {
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                guard pending == nil else { throw MediaFailure("В master-плейлисте пропущена ссылка на качество.") }
                pending = attributes(line)
                // Separate audio renditions need muxing; never silently save video only.
                if audioOrder == nil, pending?["AUDIO"] != nil {
                    throw MediaFailure("Этот HLS использует отдельное аудио. Такой формат пока не поддерживается.", preventsContinuation: true)
                }
            } else if !line.hasPrefix("#"), let info = pending {
                pending = nil
                if let selectedAudio, info["AUDIO"] != selectedAudio.group { continue }
                let dimensions = (info["RESOLUTION"] ?? "0x0").split(separator: "x").compactMap { Int($0) }
                result.append(VideoQuality(url: try HTTPClient.webURL(line, relativeTo: url),
                                           width: dimensions.first ?? 0,
                                           height: dimensions.count == 2 ? dimensions[1] : 0,
                                           bandwidth: Int(info["BANDWIDTH"] ?? "0") ?? 0,
                                           audioURL: selectedAudio?.url))
            }
        }
        guard pending == nil, !result.isEmpty else { throw MediaFailure("В плеере не найдены качества видео.") }
        let sorted = result.sorted { ($0.height, $0.bandwidth) > ($1.height, $1.bandwidth) }
        guard selectedAudio != nil else { return sorted }
        var resolutions = Set<[Int]>()
        return sorted.filter { resolutions.insert([$0.width, $0.height]).inserted }
    }

    static func media(_ text: String, url: URL) throws -> MediaPlaylist {
        let content = try lines(text)
        guard content.contains("#EXT-X-ENDLIST") else {
            throw MediaFailure("Прямые эфиры и незавершённые HLS-плейлисты пока не поддерживаются.", preventsContinuation: true)
        }
        var duration: Double?
        var segments: [MediaSegment] = []
        for line in content {
            if line.hasPrefix("#EXT-X-KEY:"), attributes(line)["METHOD"] != "NONE" {
                throw MediaFailure("Зашифрованный HLS/DRM не поддерживается.", preventsContinuation: true)
            }
            if ["#EXT-X-MAP:", "#EXT-X-BYTERANGE:", "#EXT-X-DISCONTINUITY", "#EXT-X-GAP", "#EXT-X-STREAM-INF:"].contains(where: { line.hasPrefix($0) }) {
                throw MediaFailure("Этот формат HLS требует отдельной обработки и пока не поддерживается.", preventsContinuation: true)
            }
            if line.hasPrefix("#EXTINF:") {
                guard duration == nil,
                      let value = Double(line.dropFirst(8).split(separator: ",", maxSplits: 1).first ?? ""),
                      value.isFinite, value > 0 else { throw MediaFailure("Некорректная длительность сегмента HLS.") }
                duration = value
            } else if !line.hasPrefix("#") {
                guard let length = duration else { throw MediaFailure("В HLS пропущена длительность сегмента.") }
                segments.append(MediaSegment(url: try HTTPClient.webURL(line, relativeTo: url), duration: length))
                duration = nil
            }
        }
        guard duration == nil, !segments.isEmpty else { throw MediaFailure("HLS-плейлист пуст или получен не полностью.") }
        return MediaPlaylist(segments: segments)
    }
}

/// Mutable per-job request budget shared by the UI and downloader. Changes do
/// not cancel completed data or running requests; the next refill uses the new budget.
final class DownloadRequestBudget: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Int
    init(_ value: Int) { stored = Self.clamp(value) }
    static func clamp(_ value: Int) -> Int { max(1, min(value, HLSDownloader.maxParallelism)) }
    var value: Int {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = Self.clamp(newValue); lock.unlock() }
    }
}

/// Bounded parallel downloads to disk, ordered writes, and atomic publication.
/// A missing segment always fails the job; a 404 is never treated as EOF.
struct HLSDownloader: Sendable {
    let http: HTTPClient
    init(http: HTTPClient = HTTPClient()) { self.http = http }

    /// Requests per video. The CDN, not the CPU, is the limit: past this it starts answering 429/403.
    static let maxParallelism = 16

    func download(quality: VideoQuality, referer: URL, directory: URL, name: String,
                  parallelism: Int, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let partial = directory.appendingPathComponent(".rezkaload-\(UUID().uuidString).partial")
        defer { try? FileManager.default.removeItem(at: partial) }
        _ = try await download(quality: quality, referer: referer, partial: partial, resume: nil,
                               parallelism: parallelism) { progress($0.fraction) }
        try Task.checkCancellation()
        return try Self.publish(partial, directory: directory, name: name.safeFilename)
    }

    /// Appends segments to `partial` and reports a checkpoint after every write.
    /// The caller owns the partial: it is kept on failure/cancellation so the job
    /// can continue later. It continues from `resume` only when the refreshed
    /// playlist has the same segments and the file still holds the checkpoint's bytes.
    @discardableResult
    func download(quality: VideoQuality, referer: URL, partial: URL, resume: ResumeState?, parallelism: Int,
                  scratchDirectory: URL? = nil, requestBudget: DownloadRequestBudget? = nil, startTime: Double? = nil,
                  progress: @escaping @Sendable (DownloadProgress) -> Void) async throws -> MediaPlaylist {
        guard quality.audioURL == nil else { throw MediaFailure("Для этого источника нужно сохранить обе дорожки.") }
        let playlist = try await mediaPlaylist(quality.url, referer: referer)
        let first = playlist.segment(at: startTime ?? 0)
        _ = try await write(playlist, from: first, referer: referer, partial: partial, resume: resume,
                            scratchDirectory: scratchDirectory, budget: requestBudget ?? DownloadRequestBudget(parallelism),
                            progress: { progress($0) })
        return playlist
    }

    /// Resolve the video cut first, then take the audio segment covering that
    /// boundary. The muxer drops the extra audio using the streams' timestamps.
    func downloadTracks(quality: VideoQuality, referer: URL, partial: URL, audioPartial: URL,
                        resume: ResumeState?, audioResume: ResumeState?, scratchDirectory: URL,
                        budget: DownloadRequestBudget, startTime: Double?,
                        progress: @escaping @Sendable (TrackDownloadProgress) async -> Void) async throws -> Double {
        let video = try await mediaPlaylist(quality.url, referer: referer)
        let firstVideo = video.segment(at: startTime ?? 0)
        let completedAudio: DownloadProgress?
        if let url = quality.audioURL {
            let audio = try await mediaPlaylist(url, referer: referer)
            let firstAudio = audio.segment(at: firstVideo.start)
            let videoDuration = video.duration - firstVideo.start
            completedAudio = try await write(audio, from: firstAudio, referer: referer, partial: audioPartial, resume: audioResume,
                                             scratchDirectory: scratchDirectory, budget: budget) {
                await progress(TrackDownloadProgress(track: .audio, checkpoint: $0, completedAudio: nil,
                                                     remainingVideoDuration: videoDuration))
            }
        } else { completedAudio = nil }
        _ = try await write(video, from: firstVideo, referer: referer, partial: partial, resume: resume,
                            scratchDirectory: scratchDirectory, budget: budget) {
            await progress(TrackDownloadProgress(track: .video, checkpoint: $0, completedAudio: completedAudio,
                                                 remainingVideoDuration: 0))
        }
        return firstVideo.start
    }

    private func mediaPlaylist(_ url: URL, referer: URL) async throws -> MediaPlaylist {
        let document = try await http.document(url, referer: referer)
        return try HLSParser.media(document.text, url: document.url)
    }

    private func write(_ playlist: MediaPlaylist, from first: (index: Int, start: Double), referer: URL,
                       partial: URL, resume: ResumeState?, scratchDirectory: URL?, budget: DownloadRequestBudget,
                       progress: @escaping @Sendable (DownloadProgress) async -> Void) async throws -> DownloadProgress {
        try Task.checkCancellation()
        let fingerprint = playlist.fingerprint
        let manager = FileManager.default
        var start = first.index
        var bytes: Int64 = 0
        let existing = (try? manager.attributesOfItem(atPath: partial.path)[.size] as? NSNumber)?.int64Value
        if let resume, resume.fingerprint == fingerprint, resume.segmentsDone <= playlist.segments.count,
           resume.segmentsDone >= first.index, (resume.firstSegment == nil || resume.firstSegment == first.index),
           (resume.segmentsDone == first.index ? resume.bytesDone == 0 : resume.bytesDone > 0),
           let existing, existing >= resume.bytesDone {
            start = resume.segmentsDone
            bytes = resume.bytesDone
        } else if !manager.createFile(atPath: partial.path, contents: nil) {
            throw MediaFailure("Нет доступа к папке сохранения. Выберите её заново.")
        }
        let writer = try FileHandle(forWritingTo: partial)
        defer { try? writer.close() }
        // Drop bytes written after the last checkpoint (e.g. an interrupted append).
        try writer.truncate(atOffset: UInt64(bytes))
        try writer.seekToEnd()
        let scratch = (scratchDirectory ?? manager.temporaryDirectory)
            .appendingPathComponent("Rezkaload-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: scratch) }
        let total = playlist.duration - first.start
        var completedDuration = playlist.segments[first.index..<start].reduce(0) { $0 + $1.duration }
        func checkpoint(_ done: Int, isInitial: Bool = false) -> DownloadProgress {
            DownloadProgress(segmentsDone: done, segmentCount: playlist.segments.count, bytesDone: bytes,
                             durationDone: done == playlist.segments.count ? total : completedDuration, totalDuration: total,
                             resume: ResumeState(fingerprint: fingerprint, segmentsDone: done, bytesDone: bytes, firstSegment: first.index),
                             isInitial: isInitial)
        }
        await progress(checkpoint(start, isInitial: true))
        let count = playlist.segments.count
        // Sliding window: a new request starts as soon as any finishes, so one slow
        // segment no longer idles the rest. Finished segments wait in scratch until
        // they can be appended in order; the lookahead bounds how many pile up.
        try await withThrowingTaskGroup(of: (Int, URL).self) { group in
            var next = start
            var appended = start
            var inFlight = 0
            var ready: [Int: URL] = [:]
            func launch() {
                let limit = budget.value
                while inFlight < limit, next < count, next < appended + limit * 3 {
                    let index = next
                    let segment = playlist.segments[index]
                    let target = scratch.appendingPathComponent("\(index).ts")
                    group.addTask {
                        try await http.segment(segment.url, referer: referer, destination: target)
                        try Self.validateTransportStream(target)
                        return (index, target)
                    }
                    next += 1
                    inFlight += 1
                }
            }
            launch()
            while let (index, file) = try await group.next() {
                inFlight -= 1
                ready[index] = file
                while let file = ready.removeValue(forKey: appended) {
                    try Task.checkCancellation()
                    bytes += try Self.append(file, to: writer)
                    try manager.removeItem(at: file)
                    completedDuration += playlist.segments[appended].duration
                    appended += 1
                    await progress(checkpoint(appended))
                }
                launch()
            }
        }
        try writer.synchronize()
        try Task.checkCancellation()
        return checkpoint(count)
    }

    static func validateTransportStream(_ url: URL) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let bytes = Array(try file.read(upToCount: 564) ?? Data())
        guard bytes.count >= 376, bytes[0] == 0x47, bytes[188] == 0x47 else {
            throw MediaFailure("Сегмент не является MPEG-TS видео. Файл не сохранён как завершённый.", preventsContinuation: true)
        }
    }

    private static func append(_ source: URL, to writer: FileHandle) throws -> Int64 {
        let reader = try FileHandle(forReadingFrom: source)
        defer { try? reader.close() }
        var written: Int64 = 0
        while let data = try reader.read(upToCount: 1_048_576), !data.isEmpty {
            try writer.write(contentsOf: data)
            written += Int64(data.count)
        }
        return written
    }

    static func publish(_ partial: URL, directory: URL, name: String, extension ext: String = "ts") throws -> URL {
        // moveItem does not replace a destination. Retry a collision, including a
        // race with another download; never delete the user's existing file.
        for suffix in 0..<10_000 {
            let extra = suffix == 0 ? "" : " (\(suffix + 1))"
            let destination = directory.appendingPathComponent("\(name)\(extra).\(ext)")
            if FileManager.default.fileExists(atPath: destination.path) { continue }
            do { try FileManager.default.moveItem(at: partial, to: destination); return destination }
            catch {
                if FileManager.default.fileExists(atPath: destination.path) { continue }
                throw error
            }
        }
        throw MediaFailure("Не удалось выбрать свободное имя файла.")
    }
}
