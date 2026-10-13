import Foundation
import SwiftUI
import AppKit
import UserNotifications

@MainActor
final class DownloadViewModel: ObservableObject {
    @Published private(set) var downloadHistory: [DownloadItem] = [] {
        didSet { saveHistory() }
    }
    @Published var showAlert = false
    @Published var alertMessage = ""
    @Published var alertTitle = "Ошибка"
    @Published var parallelism: Int { didSet { defaults.set(parallelism, forKey: "parallelism") } }
    @Published var maxConcurrent: Int { didSet { defaults.set(maxConcurrent, forKey: "maxConcurrent"); pump() } }
    @Published var format: OutputFormat { didSet { defaults.set(format.rawValue, forKey: "outputFormat") } }
    @Published var subtitles: Bool { didSet { defaults.set(subtitles, forKey: "subtitles") } }
    @Published var seriesFolders: Bool { didSet { defaults.set(seriesFolders, forKey: "seriesFolders") } }

    private enum StopIntent { case pause, cancel }
    private let defaults = UserDefaults.standard
    private var jobs: [UUID: Task<Void, Never>] = [:]
    private var stopIntents: [UUID: StopIntent] = [:]
    private var meters: [UUID: TransferMeter] = [:]
    private var lastUIUpdate: [UUID: Date] = [:]
    private var catalogs: [URL: MediaCatalog] = [:]
    private var preparingForAppUpdate = false
    private let provider = CinemarProvider()
    private let downloader = HLSDownloader()

    init() {
        parallelism = defaults.object(forKey: "parallelism") as? Int ?? 4
        maxConcurrent = defaults.object(forKey: "maxConcurrent") as? Int ?? 2
        format = OutputFormat(rawValue: defaults.string(forKey: "outputFormat") ?? "") ?? .mp4
        subtitles = defaults.object(forKey: "subtitles") as? Bool ?? true
        seriesFolders = defaults.object(forKey: "seriesFolders") as? Bool ?? true
        if let data = defaults.data(forKey: "downloadHistory"),
           let saved = try? JSONDecoder().decode([DownloadItem].self, from: data) {
            downloadHistory = saved.map { item in
                var item = item
                item.speed = nil; item.remainingSeconds = nil
                if item.status == .downloading {
                    if item.spec != nil {
                        // Continue from the saved checkpoint instead of starting over.
                        item.status = .queued
                        item.stage = nil
                    } else {
                        item.status = .failed
                        item.errorMessage = "Загрузка прервана завершением приложения. Начните её заново из карточки."
                    }
                }
                return item
            }
        }
        Task { pump() }
    }

    var hasActive: Bool { downloadHistory.contains { $0.status == .queued || $0.status == .downloading } }
    var hasPaused: Bool { downloadHistory.contains { $0.status == .paused } }

    // MARK: Queue

    func enqueue(_ specs: [DownloadSpec], catalog: MediaCatalog?, directory: URL) {
        if let catalog { catalogs[catalog.pageURL] = catalog }
        var position = (downloadHistory.compactMap(\.queuePosition).max() ?? 0) + 1
        var items: [DownloadItem] = []
        for var spec in specs {
            spec.format = format; spec.subtitles = subtitles; spec.seriesFolders = seriesFolders
            items.append(DownloadItem(spec: spec, directoryURL: directory, position: position))
            position += 1
        }
        downloadHistory.insert(contentsOf: items, at: 0)
        pump()
    }

    /// Starts queued jobs in queue order until the concurrency limit is reached.
    private func pump() {
        guard !preparingForAppUpdate else { return }
        let free = max(0, maxConcurrent - jobs.count)
        guard free > 0 else { return }
        let next = downloadHistory.filter { $0.status == .queued && jobs[$0.id] == nil }
            .sorted { ($0.queuePosition ?? 0) < ($1.queuePosition ?? 0) }
        for item in next.prefix(free) { start(item.id) }
    }

    private func start(_ id: UUID) {
        update(id) { $0.status = .downloading; $0.stage = "Подготовка…"; $0.errorMessage = nil; $0.note = nil }
        meters[id] = TransferMeter()
        jobs[id] = Task {
            await run(id)
            jobs[id] = nil
            meters[id] = nil
            lastUIUpdate[id] = nil
            pump()
        }
    }

    func pause(_ item: DownloadItem) {
        if jobs[item.id] != nil { stopIntents[item.id] = .pause; jobs[item.id]?.cancel() }
        else if item.status == .queued { update(item.id) { $0.status = .paused } }
    }

    /// Continues a paused/stopped/failed job from its checkpoint, or downloads a
    /// completed video again after its file was deleted.
    func resume(_ item: DownloadItem) {
        let redownload = item.status == .completed && item.filePath == nil
        guard item.spec != nil, redownload || [.paused, .failed, .cancelled].contains(item.status) else { return }
        update(item.id) {
            $0.status = .queued; $0.errorMessage = nil; $0.stage = nil
            if redownload { $0.progress = 0; $0.resume = nil; $0.bytesDone = nil; $0.note = nil; $0.watched = nil }
        }
        pump()
    }

    func pauseAll() { for item in downloadHistory where item.status == .queued || item.status == .downloading { pause(item) } }
    func resumeAll() { for item in downloadHistory where item.status == .paused { resume(item) } }

    /// Called only when the user commits to installing an app update. Stops the
    /// queue, drains writers/requests, and persists resume checkpoints before
    /// Sparkle is allowed to terminate this process. Partial files are not deleted.
    func prepareForAppUpdate() async {
        if preparingForAppUpdate {
            for task in Array(jobs.values) { await task.value }
            return
        }
        preparingForAppUpdate = true
        let plan = UpdateRestartPlan(items: downloadHistory)
        let running = Array(jobs.values)
        pauseAll()
        for task in running { await task.value }
        downloadHistory = downloadHistory.map(plan.restored)
        saveHistory()
        // This is a termination barrier, not periodic preferences flushing.
        defaults.synchronize()
    }

    /// If installation/authorization is cancelled, restart only the jobs that
    /// were active before the update; previously paused jobs remain paused.
    func cancelAppUpdatePreparation() {
        guard preparingForAppUpdate else { return }
        preparingForAppUpdate = false
        pump()
    }

    /// Stops a job and takes it out of the queue. Received data is kept so it can
    /// be continued; deleting the record removes it.
    func cancel(_ item: DownloadItem) {
        if jobs[item.id] != nil { stopIntents[item.id] = .cancel; jobs[item.id]?.cancel(); return }
        guard item.status == .queued || item.status == .paused else { return }
        update(item.id) { $0.status = .cancelled; $0.stage = nil }
    }

    /// Queue order: lower position starts first.
    func move(_ item: DownloadItem, by offset: Int) {
        let queue = downloadHistory.filter { $0.status == .queued || $0.status == .paused }
            .sorted { ($0.queuePosition ?? 0) < ($1.queuePosition ?? 0) }
        guard let index = queue.firstIndex(where: { $0.id == item.id }), queue.indices.contains(index + offset) else { return }
        let other = queue[index + offset]
        let mine = item.queuePosition, theirs = other.queuePosition
        update(item.id) { $0.queuePosition = theirs }
        update(other.id) { $0.queuePosition = mine }
    }

    func moveToFront(_ item: DownloadItem) {
        let first = downloadHistory.compactMap(\.queuePosition).min() ?? 0
        update(item.id) { $0.queuePosition = first - 1 }
    }

    func queueIndex(_ item: DownloadItem) -> (index: Int, count: Int)? {
        let queue = downloadHistory.filter { $0.status == .queued || $0.status == .paused }
            .sorted { ($0.queuePosition ?? 0) < ($1.queuePosition ?? 0) }
        return queue.firstIndex { $0.id == item.id }.map { ($0, queue.count) }
    }

    // MARK: Job

    private func run(_ id: UUID) async {
        guard let item = downloadHistory.first(where: { $0.id == id }), let spec = item.spec else { return }
        let started = Date()
        var root: URL?
        var scoped = false
        defer { if scoped { root?.stopAccessingSecurityScopedResource() } }
        do {
            let base = try directoryURL(of: item)
            root = base
            scoped = base.startAccessingSecurityScopedResource()
            let location = spec.outputLocation
            let folder = location.folders.reduce(base) { $0.appendingPathComponent($1, isDirectory: true) }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let partial = folder.appendingPathComponent(item.partialName)
            var source: PlaybackSource?
            for attempt in 0..<2 {
                do {
                    setStage(id, "Получаем источник…")
                    let catalog: MediaCatalog
                    if attempt == 0, let cached = catalogs[spec.pageURL] { catalog = cached }
                    else {
                        catalog = try await provider.catalog(at: spec.pageURL)
                        catalogs[spec.pageURL] = catalog
                    }
                    // Resolve just before downloading: CDN tokens from the preview can expire.
                    let resolved = try await provider.source(catalog: catalog, voice: spec.voice(in: catalog))
                    guard let quality = resolved.quality(closestTo: spec.qualityHeight) else {
                        throw MediaFailure("Плеер не вернул ни одного качества.")
                    }
                    setStage(id, nil)
                    let resume = downloadHistory.first { $0.id == id }?.resume
                    try await downloader.download(quality: quality, referer: resolved.referer, partial: partial,
                                                  resume: resume, parallelism: parallelism) { [weak self] progress in
                        Task { @MainActor in self?.record(id, progress) }
                    }
                    source = resolved
                    break
                } catch let status as HTTPStatusFailure where attempt == 0 && [403, 410].contains(status.code) {
                    // Refresh the card once; identical segments continue from the checkpoint.
                    catalogs[spec.pageURL] = nil
                    continue
                }
            }
            guard let source else { throw MediaFailure("Не удалось получить видео.") }
            let output = try await finish(id, spec: spec, partial: partial, folder: folder, name: location.name)
            if spec.subtitles, !source.subtitles.isEmpty {
                setStage(id, "Загружаем субтитры…")
                if let failure = await saveSubtitles(source, beside: output) { update(id) { $0.note = failure } }
            }
            update(id) {
                $0.status = .completed; $0.progress = 100; $0.filePath = output; $0.resume = nil
                $0.stage = nil; $0.speed = nil; $0.remainingSeconds = nil
                $0.timeSpend = Self.elapsed(Date().timeIntervalSince(started))
            }
            notify(title: spec.displayName)
        } catch {
            let intent = stopIntents.removeValue(forKey: id)
            let cancelled = Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled
            if intent == .pause && cancelled {
                update(id) { $0.status = .paused; $0.stage = nil; $0.speed = nil; $0.remainingSeconds = nil }
            } else if cancelled {
                update(id) { $0.status = .cancelled; $0.stage = nil; $0.speed = nil; $0.remainingSeconds = nil }
            } else {
                // The partial stays: «Повторить» continues from the checkpoint.
                update(id) {
                    $0.status = .failed; $0.errorMessage = error.localizedDescription
                    $0.stage = nil; $0.speed = nil; $0.remainingSeconds = nil
                }
            }
        }
    }

    /// Publishes the finished partial, remuxed to MP4 when requested. A remux
    /// failure keeps the complete MPEG-TS instead of losing the download.
    private func finish(_ id: UUID, spec: DownloadSpec, partial: URL, folder: URL, name: String) async throws -> URL {
        try Task.checkCancellation()
        guard spec.format == .mp4 else {
            return try HLSDownloader.publish(partial, directory: folder, name: name)
        }
        setStage(id, "Конвертация в MP4…")
        let converted = folder.appendingPathComponent(".rezkaload-\(id.uuidString).mp4")
        do {
            try await MP4Remuxer.remux(partial, to: converted) { [weak self] value in
                Task { @MainActor in self?.setStage(id, "Конвертация в MP4… \(Int(value * 100))%") }
            }
            try Task.checkCancellation()
            let output = try HLSDownloader.publish(converted, directory: folder, name: name, extension: "mp4")
            try? FileManager.default.removeItem(at: partial)
            return output
        } catch is CancellationError {
            try? FileManager.default.removeItem(at: converted)
            throw CancellationError()
        } catch {
            try? FileManager.default.removeItem(at: converted)
            try Task.checkCancellation()
            let output = try HLSDownloader.publish(partial, directory: folder, name: name)
            update(id) { $0.note = "MP4 не создан (\(error.localizedDescription)). Сохранено как .ts." }
            return output
        }
    }

    /// Saves SRT files beside the video; returns a warning instead of failing the video.
    private func saveSubtitles(_ source: PlaybackSource, beside video: URL) async -> String? {
        let base = video.deletingPathExtension()
        var failed: [String] = []
        for track in source.subtitles {
            do {
                let document = try await provider.http.document(track.url, referer: source.referer)
                let text = Subtitles.srt(fromVTT: document.text)
                guard !text.isEmpty else { throw MediaFailure("пустой файл") }
                // Hidden like dotfiles so the folder shows only videos.
                let target = base.deletingLastPathComponent()
                    .appendingPathComponent(".\(base.lastPathComponent).\(track.code).srt")
                try Data(text.utf8).write(to: target, options: .withoutOverwriting)
            } catch { failed.append(track.label) }
        }
        return failed.isEmpty ? nil : "Не сохранены субтитры: \(failed.joined(separator: ", "))."
    }

    private func record(_ id: UUID, _ progress: DownloadProgress) {
        guard let index = downloadHistory.firstIndex(where: { $0.id == id }),
              downloadHistory[index].status == .downloading,
              progress.resume.segmentsDone >= downloadHistory[index].resume?.segmentsDone ?? 0 || downloadHistory[index].resume?.fingerprint != progress.resume.fingerprint
        else { return }
        meters[id]?.add(bytes: progress.bytesDone, at: Date().timeIntervalSinceReferenceDate)
        let estimate = progress.estimatedBytes
        let remaining = meters[id]?.remainingSeconds(total: estimate, done: progress.bytesDone)
        let speed = meters[id]?.speed
        // Persist every checkpoint, but repaint at most twice a second.
        let now = Date()
        let repaint = now.timeIntervalSince(lastUIUpdate[id] ?? .distantPast) > 0.5 || progress.segmentsDone == progress.segmentCount
        if repaint { lastUIUpdate[id] = now }
        update(id) {
            $0.resume = progress.resume
            if repaint {
                $0.progress = Int(progress.fraction * 100)
                $0.bytesDone = progress.bytesDone
                $0.estimatedBytes = estimate
                $0.speed = speed
                $0.remainingSeconds = remaining
            }
        }
    }

    // MARK: History

    func remove(_ item: DownloadItem, deleteData: Bool = false) {
        if jobs[item.id] != nil {
            cancel(item)
            // Wait for the job's file handles/temporary data to close before deletion.
            return
        }
        deletePartial(item)
        if deleteData {
            do { try trashVideo(item) } catch { present(error); return }
        }
        downloadHistory.removeAll { $0.id == item.id }
    }

    /// Moves the video and its subtitles to the Trash; the record stays.
    func deleteFile(_ item: DownloadItem) {
        do { try trashVideo(item) } catch { present(error); return }
        update(item.id) { $0.filePath = nil; $0.watched = nil; $0.note = nil }
    }

    func setWatched(_ item: DownloadItem, _ watched: Bool) { update(item.id) { $0.watched = watched ? true : nil } }

    func play(_ item: DownloadItem) {
        guard let file = item.filePath, FileManager.default.fileExists(atPath: file.path) else {
            present(MediaFailure("Файл не найден: возможно, он перемещён или удалён.")); return
        }
        NSWorkspace.shared.open(file)
    }

    private func trashVideo(_ item: DownloadItem) throws {
        guard let file = item.filePath else { return }
        let directory = try directoryURL(of: item)
        let scoped = directory.startAccessingSecurityScopedResource()
        defer { if scoped { directory.stopAccessingSecurityScopedResource() } }
        let manager = FileManager.default
        let folder = file.deletingLastPathComponent()
        let prefix = file.deletingPathExtension().lastPathComponent + "."
        // Sidecars saved by this app: `.<name>.<language>.srt` (older: visible `<name>.<language>.srt`).
        let subtitles = ((try? manager.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { ($0.hasPrefix(prefix) || $0.hasPrefix("." + prefix)) && $0.lowercased().hasSuffix(".srt") }
            .map { folder.appendingPathComponent($0) }
        for url in [file] + subtitles where manager.fileExists(atPath: url.path) {
            try manager.trashItem(at: url, resultingItemURL: nil)
        }
    }

    func clearHistory() {
        for item in downloadHistory where !item.status.isActive { deletePartial(item) }
        downloadHistory.removeAll { !$0.status.isActive }
    }

    func openInFinder(_ item: DownloadItem) {
        guard let file = item.filePath else { return }
        guard FileManager.default.fileExists(atPath: file.path) else {
            present(MediaFailure("Файл не найден: возможно, он перемещён или удалён.")); return
        }
        NSWorkspace.shared.activateFileViewerSelecting([file])
    }

    func askNotificationPermission() async {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }

    private func directoryURL(of item: DownloadItem) throws -> URL {
        guard let bookmark = item.directoryBookmark else { return URL(fileURLWithPath: item.directory, isDirectory: true) }
        var stale = false
        return try URL(resolvingBookmarkData: bookmark, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &stale)
    }

    private func deletePartial(_ item: DownloadItem) {
        guard let spec = item.spec, item.status != .completed, let base = try? directoryURL(of: item) else { return }
        let scoped = base.startAccessingSecurityScopedResource()
        defer { if scoped { base.stopAccessingSecurityScopedResource() } }
        let folder = spec.outputLocation.folders.reduce(base) { $0.appendingPathComponent($1, isDirectory: true) }
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(item.partialName))
    }

    private func update(_ id: UUID, change: (inout DownloadItem) -> Void) {
        guard let index = downloadHistory.firstIndex(where: { $0.id == id }) else { return }
        change(&downloadHistory[index])
    }
    private func setStage(_ id: UUID, _ stage: String?) {
        update(id) { item in
            guard item.status == .downloading else { return }
            item.stage = stage
        }
    }
    private func saveHistory() {
        if let data = try? JSONEncoder().encode(downloadHistory) {
            defaults.set(data, forKey: "downloadHistory")
        }
    }
    private func present(_ error: Error) { alertMessage = error.localizedDescription; showAlert = true }
    private func notify(title: String) {
        let content = UNMutableNotificationContent()
        content.title = title; content.body = "Загрузка завершена"; content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
    private static func elapsed(_ interval: TimeInterval) -> String {
        let seconds = Int(interval)
        return seconds >= 3600 ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            : String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}
