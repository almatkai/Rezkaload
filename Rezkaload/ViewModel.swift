import Foundation
import Combine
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
    @Published var parallelism: Int {
        didSet {
            defaults.set(parallelism, forKey: "parallelism")
            for item in downloadHistory where item.parallelism == nil { budgets[item.id]?.value = parallelism }
        }
    }
    @Published var maxConcurrent: Int { didSet { defaults.set(maxConcurrent, forKey: "maxConcurrent"); rebalance() } }
    @Published var format: OutputFormat { didSet { defaults.set(format.rawValue, forKey: "outputFormat") } }
    @Published var subtitles: Bool { didSet { defaults.set(subtitles, forKey: "subtitles") } }
    @Published var seriesFolders: Bool { didSet { defaults.set(seriesFolders, forKey: "seriesFolders") } }
    @Published private(set) var cacheBytes: Int64 = 0
    @Published private(set) var cacheAccessWarning: String?
    @Published private(set) var removingIDs: Set<UUID> = []

    private enum StopIntent { case pause, cancel, yield }
    private var budgets: [UUID: DownloadRequestBudget] = [:]
    private let defaults: UserDefaults
    private let cache: DownloadCache
    private var jobs: [UUID: Task<Void, Never>] = [:]
    private var stopIntents: [UUID: StopIntent] = [:]
    private var meters: [UUID: TransferMeter] = [:]
    private var lastUIUpdate: [UUID: Date] = [:]
    private var checkpoints = DownloadCheckpointBuffer()
    private var audioCheckpoints = DownloadCheckpointBuffer()
    private var checkpointTask: Task<Void, Never>?
    private var historyWrite = HistoryWriteSchedule()
    private var historySaveTask: Task<Void, Never>?
    private var terminationObservation: AnyCancellable?
    private var catalogs: [URL: MediaCatalog] = [:]
    private var cacheScanID = UUID()
    private var cacheRefreshTask: Task<Void, Never>?
    private var preparingForAppUpdate = false
    private let provider: CinemarProvider
    private let downloader: HLSDownloader
    private let posters = PosterStore()
    private var posterLoads: [URL: Task<NSImage?, Never>] = [:]

    init(defaults: UserDefaults = .standard, cache: DownloadCache = DownloadCache(),
         http: HTTPClient = HTTPClient(), automaticallyStart: Bool = true) {
        self.defaults = defaults
        self.cache = cache
        provider = CinemarProvider(http: http)
        downloader = HLSDownloader(http: http)
        parallelism = defaults.object(forKey: "parallelism") as? Int ?? 4
        maxConcurrent = defaults.object(forKey: "maxConcurrent") as? Int ?? 2
        format = OutputFormat(rawValue: defaults.string(forKey: "outputFormat") ?? "") ?? .mp4
        subtitles = defaults.object(forKey: "subtitles") as? Bool ?? true
        seriesFolders = defaults.object(forKey: "seriesFolders") as? Bool ?? true
        if let data = defaults.data(forKey: "downloadHistory"),
           let saved = try? JSONDecoder().decode([DownloadItem].self, from: data) {
            downloadHistory = saved.map { item in
                var item = item
                item.speed = nil; item.remainingSeconds = nil; item.isSelected = false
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
        terminationObservation = NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.flushHistory() } }
        Task {
            await refreshCacheUsage()
            if automaticallyStart { pump() }
        }
    }

    var cacheSizeText: String {
        let size = ByteCountFormatter.string(fromByteCount: cacheBytes, countStyle: .file)
        return cacheAccessWarning == nil ? size : "не менее \(size)"
    }

    var selectedItems: [DownloadItem] { downloadHistory.filter { $0.isSelected && !removingIDs.contains($0.id) } }
    var watchableSelection: [DownloadItem] { selectedItems.filter { $0.status == .completed && $0.filePath != nil } }

    func select(_ item: DownloadItem, _ selected: Bool) {
        guard !removingIDs.contains(item.id) else { return }
        update(item.id) { $0.isSelected = selected }
    }
    func selectAll(_ selected: Bool) {
        downloadHistory = downloadHistory.map {
            var item = $0
            item.isSelected = selected && !removingIDs.contains(item.id)
            return item
        }
    }
    func markSelectionWatched(_ watched: Bool) {
        for item in watchableSelection { setWatched(item, watched) }
    }
    func removeItems(_ items: [DownloadItem], deleteData: Bool) {
        // Reserve every removal synchronously before any freed slot can restart it.
        for item in items { remove(item, deleteData: deleteData) }
    }
    func parallelism(for item: DownloadItem) -> Int { DownloadRequestBudget.clamp(item.parallelism ?? parallelism) }
    func setParallelism(_ value: Int?, for item: DownloadItem) {
        guard !removingIDs.contains(item.id) else { return }
        update(item.id) { $0.parallelism = value.map(DownloadRequestBudget.clamp) }
        budgets[item.id]?.value = value ?? parallelism
    }

    var hasActive: Bool { downloadHistory.contains { $0.status == .queued || $0.status == .downloading } }
    var hasPaused: Bool { downloadHistory.contains { $0.status == .paused } }

    // MARK: Queue

    /// Receiving a card is synchronous and offline. Existing downloads and bookmarks
    /// retain their state; only an explicitly supplied last-known hint is updated.
    @discardableResult
    func recordWatchMedia(_ media: WatchMedia) -> DownloadItem? {
        return WatchHistory.record(media, in: &downloadHistory, directory: defaultDirectoryURL(),
                                   format: format, subtitles: subtitles, seriesFolders: seriesFolders)
    }

    /// Resolves the default download folder from user preferences if set.
    func defaultDirectoryURL() -> URL? {
        guard let bookmarkData = UserDefaults.standard.data(forKey: "directoryBookmark") else { return nil }
        var isStale = false
        return try? URL(resolvingBookmarkData: bookmarkData, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &isStale)
    }

    /// Records an online stream in download history, preserving its position
    /// and enabling the user to later download it for offline viewing.
    @discardableResult
    func recordStream(spec: DownloadSpec, streamItem: StreamItem, directory: URL?) -> DownloadItem {
        var spec = spec
        spec.format = format; spec.subtitles = subtitles; spec.seriesFolders = seriesFolders
        if let index = downloadHistory.firstIndex(where: {
            $0.spec?.pageURL == spec.pageURL &&
            $0.spec?.folderTitles == spec.folderTitles &&
            $0.spec?.voiceTitle == spec.voiceTitle &&
            $0.spec?.qualityHeight == spec.qualityHeight
        }) {
            var item = downloadHistory[index]
            item.downloadedDate = Date()
            item.streamURL = streamItem.url
            item.streamReferer = streamItem.referer
            item.streamAudioURL = streamItem.audioURL
            if item.playbackDuration == nil {
                item.playbackDuration = streamItem.duration
            }
            if let saved = StreamResumeStore.position(for: streamItem.id, duration: streamItem.duration) {
                if item.playbackPosition == nil || item.playbackPosition == 0 {
                    item.playbackPosition = saved
                }
            }
            downloadHistory[index] = item
            return item
        }

        let dir = directory ?? defaultDirectoryURL()
        var item = DownloadItem(streamSpec: spec, streamURL: streamItem.url, referer: streamItem.referer, directoryURL: dir)
        item.playbackDuration = streamItem.duration
        item.streamAudioURL = streamItem.audioURL
        if let saved = StreamResumeStore.position(for: streamItem.id, duration: streamItem.duration) {
            item.playbackPosition = saved
        }
        downloadHistory.insert(item, at: 0)
        return item
    }

    /// Queues a previously streamed item for download so that the user can continue
    /// watching offline: the whole video, or from `startTime` to its end.
    func enqueueStreamForDownload(_ item: DownloadItem, from startTime: Double? = nil, fallbackDirectory: URL? = nil) {
        guard let index = downloadHistory.firstIndex(where: { $0.id == item.id }),
              var spec = downloadHistory[index].spec else { return }

        var targetDirectory: URL?
        if let base = try? directoryURL(of: downloadHistory[index]) {
            targetDirectory = base
        } else {
            targetDirectory = fallbackDirectory ?? defaultDirectoryURL()
        }

        guard let directory = targetDirectory else {
            present(MediaFailure("Чтобы скачать видео для просмотра в офлайне, выберите папку в настройках или панели сохранения."))
            return
        }

        spec.format = format; spec.subtitles = subtitles; spec.seriesFolders = seriesFolders
        var updated = downloadHistory[index]
        if spec.startTime != startTime {
            // A checkpoint for another range would splice the wrong segments.
            updated.resume = nil; updated.audioResume = nil
            updated.progress = 0; updated.bytesDone = nil; updated.estimatedBytes = nil
        }
        spec.startTime = startTime
        updated.spec = spec
        updated.directory = directory.path
        updated.directoryBookmark = try? directory.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        updated.status = .queued
        updated.queuePosition = (downloadHistory.compactMap(\.queuePosition).max() ?? 0) + 1
        updated.errorMessage = nil
        updated.stage = nil
        updated.recovery = nil
        // updated.playbackPosition and updated.playbackDuration are preserved!
        downloadHistory[index] = updated
        pump()
    }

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
        let free = max(0, max(1, maxConcurrent) - jobs.count)
        guard free > 0 else { return }
        let next = downloadHistory.filter { $0.status == .queued && $0.displayState != .unavailable && jobs[$0.id] == nil && !removingIDs.contains($0.id) }
            .sorted { ($0.queuePosition ?? 0) < ($1.queuePosition ?? 0) }
        for item in next.prefix(free) { start(item.id) }
    }

    /// Lowering concurrency or choosing «Скачать первым» yields excess jobs,
    /// drains their writers, then resumes them from checkpoints in queue order.
    private func rebalance() {
        guard !preparingForAppUpdate else { return }
        let candidates = downloadHistory.filter {
            ($0.status == .queued || jobs[$0.id] != nil) && $0.displayState != .unavailable &&
                stopIntents[$0.id] == nil && !removingIDs.contains($0.id)
        }.sorted { ($0.queuePosition ?? 0) < ($1.queuePosition ?? 0) }
        let desired = Set(candidates.prefix(max(1, maxConcurrent)).map(\.id))
        for item in candidates where jobs[item.id] != nil && !desired.contains(item.id) {
            stopIntents[item.id] = .yield
            jobs[item.id]?.cancel()
        }
        pump()
    }

    private func start(_ id: UUID) {
        refreshRecovery(id)
        update(id) { if $0.recovery == .restartRequired { Self.resetForRestart(&$0) } }
        if let item = downloadHistory.first(where: { $0.id == id }) {
            budgets[id] = DownloadRequestBudget(parallelism(for: item))
        }
        update(id) { $0.status = .downloading; $0.stage = "Подготовка…"; $0.errorMessage = nil; $0.note = nil; $0.recovery = nil }
        meters[id] = TransferMeter()
        jobs[id] = Task {
            await run(id)
            jobs[id] = nil
            stopIntents[id] = nil
            meters[id] = nil
            budgets[id] = nil
            lastUIUpdate[id] = nil
            pump()
        }
    }

    func pause(_ item: DownloadItem) {
        guard !removingIDs.contains(item.id) else { return }
        flushCheckpoint(item.id)
        if jobs[item.id] != nil { stopIntents[item.id] = .pause; jobs[item.id]?.cancel() }
        else if item.status == .queued { update(item.id) { $0.status = .paused } }
    }

    /// Continues a paused/stopped/failed job from its checkpoint, or downloads a
    /// completed video again after its file was deleted.
    func resume(_ item: DownloadItem) {
        guard !removingIDs.contains(item.id), jobs[item.id] == nil else { return }
        refreshRecovery(item.id)
        guard let current = downloadHistory.first(where: { $0.id == item.id }),
              current.spec != nil, current.displayState != .unavailable,
              current.displayState == .restartRequired || [.paused, .failed, .cancelled].contains(current.status) else { return }
        update(item.id) {
            if current.displayState == .restartRequired { Self.resetForRestart(&$0) }
            $0.status = .queued; $0.errorMessage = nil; $0.stage = nil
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
        flushHistory()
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
        flushCheckpoint(item.id)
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
        rebalance()
    }

    func moveToFront(_ item: DownloadItem) {
        guard let current = downloadHistory.first(where: { $0.id == item.id }), current.spec != nil,
              !removingIDs.contains(item.id), !preparingForAppUpdate,
              current.status != .completed, current.displayState != .unavailable else { return }
        refreshRecovery(item.id)
        let first = downloadHistory.compactMap(\.queuePosition).min() ?? 0
        update(item.id) {
            $0.queuePosition = first - 1
            if jobs[item.id] == nil {
                if $0.displayState == .restartRequired { Self.resetForRestart(&$0) }
                $0.status = .queued; $0.errorMessage = nil; $0.stage = nil
            }
        }
        // A paused job may still be draining. Resume only after its writer closes.
        if stopIntents[item.id] != nil { stopIntents[item.id] = .yield }
        rebalance()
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
            let audioPartial = folder.appendingPathComponent(item.audioPartialName)
            let budget = budgets[id] ?? DownloadRequestBudget(parallelism(for: item))
            var source: PlaybackSource?
            var hasSeparateAudio = false
            var fileStart: Double?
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
                    let current = downloadHistory.first { $0.id == id }
                    let start = try await downloader.downloadTracks(quality: quality, referer: resolved.referer,
                        partial: partial, audioPartial: audioPartial, resume: checkpoints.pending[id] ?? current?.resume,
                        audioResume: audioCheckpoints.pending[id] ?? current?.audioResume,
                        scratchDirectory: cache.chunksDirectory(for: id), budget: budget, startTime: spec.startTime) { [weak self] progress in
                            await self?.record(id, progress)
                        }
                    fileStart = spec.startTime.map { _ in start }
                    hasSeparateAudio = quality.audioURL != nil
                    source = resolved
                    break
                } catch let status as HTTPStatusFailure where attempt == 0 && [403, 410].contains(status.code) {
                    // Refresh the card once; identical segments continue from the checkpoint.
                    catalogs[spec.pageURL] = nil
                    continue
                }
            }
            guard let source else { throw MediaFailure("Не удалось получить видео.") }
            let output = try await finish(id, spec: spec, partial: partial, audio: hasSeparateAudio ? audioPartial : nil,
                                          folder: folder, name: location.name)
            // Remember a published file immediately, even if a deletion request
            // arrives while subtitles are finishing.
            // The file begins at a segment boundary: the player maps positions through it.
            update(id) { $0.filePath = output; if let fileStart { $0.spec?.startTime = fileStart } }
            if spec.subtitles, !source.subtitles.isEmpty {
                setStage(id, "Загружаем субтитры…")
                if let failure = await saveSubtitles(source, beside: output, shift: fileStart ?? 0) { appendNote(failure, to: id) }
            }
            do { try cache.remove(for: id, outputDirectory: folder) }
            catch { appendNote("Не удалось полностью очистить кеш: \(error.localizedDescription)", to: id) }
            update(id) {
                $0.status = .completed; $0.progress = 100; $0.filePath = output; $0.resume = nil; $0.audioResume = nil
                $0.stage = nil; $0.speed = nil; $0.remainingSeconds = nil
                $0.timeSpend = Self.elapsed(Date().timeIntervalSince(started))
            }
            notify(title: spec.displayName)
        } catch {
            let intent = stopIntents.removeValue(forKey: id)
            let cancelled = Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled
            if intent == .yield && cancelled {
                update(id) { $0.status = .queued; $0.stage = nil; $0.speed = nil; $0.remainingSeconds = nil }
            } else if intent == .pause && cancelled {
                update(id) { $0.status = .paused; $0.stage = nil; $0.speed = nil; $0.remainingSeconds = nil }
            } else if cancelled {
                update(id) { $0.status = .cancelled; $0.stage = nil; $0.speed = nil; $0.remainingSeconds = nil }
            } else {
                // The partial stays: «Повторить» continues from the checkpoint.
                update(id) {
                    $0.status = .failed; $0.errorMessage = error.localizedDescription
                    if (error as? MediaFailure)?.preventsContinuation == true ||
                        [400, 401, 404, 410, 422].contains((error as? HTTPStatusFailure)?.code ?? 0) {
                        $0.recovery = .unavailable
                    }
                    $0.stage = nil; $0.speed = nil; $0.remainingSeconds = nil
                }
            }
        }
    }

    /// Publishes the finished partial, remuxed to MP4 when requested. A remux
    /// failure keeps the complete MPEG-TS instead of losing the download.
    private func finish(_ id: UUID, spec: DownloadSpec, partial: URL, audio: URL?, folder: URL, name: String) async throws -> URL {
        try Task.checkCancellation()
        guard spec.format == .mp4 || audio != nil else {
            return try HLSDownloader.publish(partial, directory: folder, name: name)
        }
        setStage(id, "Конвертация в MP4…")
        let converted = folder.appendingPathComponent(".rezkaload-\(id.uuidString).mp4")
        do {
            try await MP4Remuxer.remux(partial, audio: audio, to: converted) { [weak self] value in
                Task { @MainActor in self?.setStage(id, "Конвертация в MP4… \(Int(value * 100))%") }
            }
            try Task.checkCancellation()
            let output = try HLSDownloader.publish(converted, directory: folder, name: name, extension: "mp4")
            if audio != nil, spec.format == .ts { appendNote("Отдельные дорожки объединены в MP4 вместо MPEG-TS.", to: id) }
            return output
        } catch is CancellationError {
            try? FileManager.default.removeItem(at: converted)
            throw CancellationError()
        } catch {
            try? FileManager.default.removeItem(at: converted)
            try Task.checkCancellation()
            // The TS partial has no audio. Keep both checkpoints, never publish it on failure.
            if audio != nil { throw error }
            let output = try HLSDownloader.publish(partial, directory: folder, name: name)
            appendNote("MP4 не создан (\(error.localizedDescription)). Сохранено как .ts.", to: id)
            return output
        }
    }

    private func appendNote(_ note: String, to id: UUID) {
        update(id) { $0.note = [$0.note, note].compactMap { $0 }.joined(separator: " ") }
    }

    /// Saves SRT files beside the video; returns a warning instead of failing the video.
    private func saveSubtitles(_ source: PlaybackSource, beside video: URL, shift: Double) async -> String? {
        let base = video.deletingPathExtension()
        var failed: [String] = []
        for track in source.subtitles {
            do {
                let document = try await provider.http.document(track.url, referer: source.referer)
                let text = Subtitles.srt(fromVTT: document.text, shift: shift)
                guard !text.isEmpty else { throw MediaFailure("пустой файл") }
                // Hidden like dotfiles so the folder shows only videos.
                let target = base.deletingLastPathComponent()
                    .appendingPathComponent(".\(base.lastPathComponent).\(track.code).srt")
                try Data(text.utf8).write(to: target, options: .withoutOverwriting)
            } catch { failed.append(track.label) }
        }
        return failed.isEmpty ? nil : "Не сохранены субтитры: \(failed.joined(separator: ", "))."
    }

    private func record(_ id: UUID, _ progress: TrackDownloadProgress) {
        guard !removingIDs.contains(id),
              let item = downloadHistory.first(where: { $0.id == id }), item.status == .downloading else { return }
        let checkpoint = progress.checkpoint
        switch progress.track {
        case .audio:
            guard audioCheckpoints.record(id, resume: checkpoint.resume, persisted: item.audioResume,
                                          validated: checkpoint.isInitial) else { return }
        case .video:
            guard checkpoints.record(id, resume: checkpoint.resume, persisted: item.resume,
                                     validated: checkpoint.isInitial) else { return }
        }
        meters[id]?.add(bytes: progress.bytesDone, at: Date().timeIntervalSinceReferenceDate)
        let estimate = progress.estimatedBytes
        let remaining = meters[id]?.remainingSeconds(total: estimate, done: progress.bytesDone)
        let speed = meters[id]?.speed
        // Checkpoints are batched independently of the progress UI and JSON encoding.
        if checkpointTask == nil {
            checkpointTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self else { return }
                self.checkpointTask = nil
                self.flushCheckpoints()
            }
        }
        let now = Date()
        let repaint = now.timeIntervalSince(lastUIUpdate[id] ?? .distantPast) > 0.5 || checkpoint.segmentsDone == checkpoint.segmentCount
        guard repaint else { return }
        lastUIUpdate[id] = now
        update(id) {
            // A refreshed playlist may temporarily have fewer confirmed segments.
            $0.progress = max($0.progress, Int(progress.fraction * 100))
            $0.bytesDone = progress.bytesDone
            $0.estimatedBytes = estimate
            $0.speed = speed
            $0.remainingSeconds = remaining
        }
    }

    // MARK: History

    func remove(_ item: DownloadItem, deleteData: Bool = false) {
        guard downloadHistory.contains(where: { $0.id == item.id }),
              removingIDs.insert(item.id).inserted else { return }
        let job = jobs[item.id]
        if let job {
            stopIntents[item.id] = .cancel
            job.cancel()
        }
        Task {
            // Cancellation alone is not deletion. Await all segment requests and
            // the writer/remuxer before unlinking any working data.
            if let job { await job.value }
            defer { removingIDs.remove(item.id); pump() }
            guard let current = downloadHistory.first(where: { $0.id == item.id }) else { return }
            do {
                try deleteTemporaryFiles(current)
                if deleteData { try trashVideo(current) }
                downloadHistory.removeAll { $0.id == item.id }
            } catch { present(error) } // Keep the record if cleanup failed: allow a retry.
            await refreshCacheUsage()
        }
    }

    /// Moves the video and its subtitles to the Trash; the record stays. The
    /// bookmark stays too: the video can still be continued online.
    func deleteFile(_ item: DownloadItem) {
        do { try trashVideo(item) } catch { present(error); return }
        update(item.id) { $0.filePath = nil; $0.watched = nil; $0.note = nil; $0.recovery = .restartRequired }
    }

    func setWatched(_ item: DownloadItem, _ watched: Bool) { update(item.id) { $0.watched = watched ? true : nil } }

    // MARK: Posters

    /// Offers use only an already cached cover; receiving a card performs no network I/O.
    func cachedWatchPoster(_ media: WatchMedia) -> NSImage? {
        guard let page = media.pageURL,
              let link = downloadHistory.first(where: { $0.spec?.pageURL == page && $0.spec?.posterURL != nil })?.spec?.posterURL else { return nil }
        return NSImage(contentsOf: posters.file(for: link))
    }

    /// The row cover from disk, downloaded once per page. Records saved before
    /// covers were kept find the link on the page and remember it.
    func poster(for item: DownloadItem) async -> NSImage? {
        guard let spec = item.spec, spec.pageURL.pathExtension.lowercased() != "m3u8" else { return nil }
        let page = spec.pageURL
        if let load = posterLoads[page] { return await load.value }
        let known = spec.posterURL
        let load = Task { [weak self, posters, provider] () -> NSImage? in
            var link = known
            if link == nil, let document = try? await provider.http.document(page) {
                link = try? CinemarProvider.metadata(html: document.text, url: document.url).posterURL
                if let link { self?.rememberPoster(link, page: page) }
            }
            guard let link, let file = try? await posters.fetch(link, referer: page, http: provider.http) else { return nil }
            return NSImage(contentsOf: file)
        }
        posterLoads[page] = load
        let image = await load.value
        // Offline now is not missing forever: the next appearance tries again.
        if image == nil { posterLoads[page] = nil }
        return image
    }

    private func rememberPoster(_ link: URL, page: URL) {
        for item in downloadHistory where item.spec?.pageURL == page && item.spec?.posterURL == nil {
            update(item.id) { $0.spec?.posterURL = link }
        }
    }

    // MARK: Playback

    /// The completed file to play if present on disk, else nil for online streaming fallback.
    func playableFile(_ item: DownloadItem) -> URL? {
        guard let file = item.filePath, FileManager.default.fileExists(atPath: file.path) else {
            return nil
        }
        return file
    }

    /// The previous behaviour: hand the file to the system player.
    func openExternal(_ item: DownloadItem) {
        guard let file = playableFile(item) else {
            present(MediaFailure("Файл не найден: возможно, он перемещён или удалён."))
            return
        }
        NSWorkspace.shared.open(file)
    }

    /// Stores the player bookmark. Near the end of a known duration the video
    /// counts as watched and the bookmark is dropped instead of saved.
    func savePlayback(_ id: UUID, position: Double, duration: Double?) {
        update(id) {
            if let duration, duration.isFinite, duration > 0 { $0.playbackDuration = duration }
            if PlaybackResume.isFinished(position: position, duration: $0.playbackDuration) {
                $0.playbackPosition = nil; $0.watched = true
            } else {
                $0.playbackPosition = position
            }
        }
    }

    func markPlaybackFinished(_ id: UUID) { update(id) { $0.playbackPosition = nil; $0.watched = true } }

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
        for item in downloadHistory where !item.status.isActive { remove(item) }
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

    /// Also used by the player to open the folder's security scope.
    func directoryURL(of item: DownloadItem) throws -> URL {
        guard let bookmark = item.directoryBookmark else { return URL(fileURLWithPath: item.directory, isDirectory: true) }
        var stale = false
        return try URL(resolvingBookmarkData: bookmark, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &stale)
    }

    private func deleteTemporaryFiles(_ item: DownloadItem) throws {
        let base: URL
        do { base = try directoryURL(of: item) }
        catch {
            try cache.remove(for: item.id, outputDirectory: nil)
            throw error
        }
        let scoped = base.startAccessingSecurityScopedResource()
        defer { if scoped { base.stopAccessingSecurityScopedResource() } }
        let folder = (item.spec?.outputLocation.folders ?? []).reduce(base) { $0.appendingPathComponent($1, isDirectory: true) }
        try cache.remove(for: item.id, outputDirectory: folder)
    }

    private static func resetForRestart(_ item: inout DownloadItem) {
        item.resume = nil; item.audioResume = nil; item.progress = 0; item.bytesDone = nil; item.estimatedBytes = nil
        item.speed = nil; item.remainingSeconds = nil; item.recovery = nil; item.note = nil
        item.watched = nil; item.playbackPosition = nil; item.playbackDuration = nil
    }

    /// Distinguish lost data from a disconnected/inaccessible destination. Never
    /// inspect an active writer, and never promise resume using a stale checkpoint.
    private func refreshRecovery(_ id: UUID) {
        guard jobs[id] == nil, !removingIDs.contains(id),
              let item = downloadHistory.first(where: { $0.id == id }), item.recovery != .unavailable else { return }
        do {
            let base = try directoryURL(of: item)
            let scoped = base.startAccessingSecurityScopedResource()
            defer { if scoped { base.stopAccessingSecurityScopedResource() } }
            // A missing drive is not evidence that its cached video was deleted.
            _ = try FileManager.default.attributesOfItem(atPath: base.path)
            let folder = (item.spec?.outputLocation.folders ?? []).reduce(base) { $0.appendingPathComponent($1, isDirectory: true) }
            let expected: [(URL, Int64)]
            if item.status == .completed, let completed = item.filePath { expected = [(completed, 1)] }
            else {
                expected = [(item.partialName, item.resume), (item.audioPartialName, item.audioResume)].compactMap { name, resume in
                    guard let resume, resume.bytesDone > 0 else { return nil }
                    return (folder.appendingPathComponent(name), resume.bytesDone)
                }
            }
            let lost = try expected.contains { file, minimum in
                do {
                    let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
                    return ((attributes[.size] as? NSNumber)?.int64Value ?? 0) < minimum
                } catch let error as NSError where error.domain == NSCocoaErrorDomain &&
                    [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) { return true }
            }
            if lost {
                update(id) {
                    $0.recovery = .restartRequired
                    if $0.status == .completed { $0.filePath = nil; $0.watched = nil }
                }
            }
        } catch { /* Access errors keep the checkpoint; cache scan reports them. */ }
    }

    /// Driven by the visible window's .task; cancels on close. Enumeration runs
    /// off the UI actor and includes actual files, not the stored progress estimate.
    func monitorCacheUsage() async {
        while !Task.isCancelled {
            await refreshCacheUsage()
            do { try await Task.sleep(nanoseconds: 2_000_000_000) }
            catch { break }
        }
    }

    func refreshCacheUsage() async {
        // Serialize scans: a scan started before deletion must not overwrite the
        // fresh zero-byte result, and await guarantees the new count is applied.
        let scanID = UUID()
        let previous = cacheRefreshTask
        let task = Task {
            if let previous { await previous.value }
            await scanCacheUsage()
        }
        cacheScanID = scanID
        cacheRefreshTask = task
        await task.value
        if cacheScanID == scanID { cacheRefreshTask = nil }
    }

    private func scanCacheUsage() async {
        var leased: [URL] = []
        var files: [URL] = []
        var unavailable: [String] = []
        for item in downloadHistory {
            refreshRecovery(item.id)
            do {
                let base = try directoryURL(of: item)
                if base.startAccessingSecurityScopedResource() { leased.append(base) }
                let folder = (item.spec?.outputLocation.folders ?? []).reduce(base) { $0.appendingPathComponent($1, isDirectory: true) }
                files += cache.workingFiles(for: item.id, outputDirectory: folder)
            } catch { unavailable.append(item.directory) }
        }
        defer { for url in leased { url.stopAccessingSecurityScopedResource() } }
        let store = cache
        let extra = files
        let usage = await Task.detached(priority: .utility) { store.usage(additionalFiles: extra) }.value
        guard !Task.isCancelled else { return }
        cacheBytes = usage.bytes
        unavailable += usage.unavailablePaths
        cacheAccessWarning = unavailable.isEmpty ? nil : "Часть временных данных недоступна. Подключите диск или заново выберите папку."
    }

    func updateStreamURLs(_ id: UUID, url: URL, referer: URL?, audioURL: URL? = nil) {
        update(id) {
            $0.streamURL = url
            $0.streamReferer = referer
            $0.streamAudioURL = audioURL
        }
    }

    private func update(_ id: UUID, change: (inout DownloadItem) -> Void) {
        guard let index = downloadHistory.firstIndex(where: { $0.id == id }) else { return }
        var item = downloadHistory[index]
        change(&item)
        if item.status != .downloading {
            let video = checkpoints.take(id)
            let audio = audioCheckpoints.take(id)
            if item.status != .completed {
                if let video { item.resume = video }
                if let audio { item.audioResume = audio }
            }
        }
        downloadHistory[index] = item
    }
    private func setStage(_ id: UUID, _ stage: String?) {
        update(id) { item in
            guard item.status == .downloading else { return }
            item.stage = stage
        }
    }
    private func flushCheckpoint(_ id: UUID) {
        let video = checkpoints.take(id)
        let audio = audioCheckpoints.take(id)
        guard video != nil || audio != nil else { return }
        update(id) {
            if let video { $0.resume = video }
            if let audio { $0.audioResume = audio }
        }
    }
    private func flushCheckpoints() {
        let pending = checkpoints.takeAll()
        let pendingAudio = audioCheckpoints.takeAll()
        guard !pending.isEmpty || !pendingAudio.isEmpty else { return }
        var history = downloadHistory
        for index in history.indices {
            if let resume = pending[history[index].id] { history[index].resume = resume }
            if let resume = pendingAudio[history[index].id] { history[index].audioResume = resume }
        }
        downloadHistory = history
    }
    private func saveHistory() {
        historyWrite.changed(now: ProcessInfo.processInfo.systemUptime)
        guard historySaveTask == nil else { return }
        historySaveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self else { return }
            self.historySaveTask = nil
            if self.historyWrite.take(now: ProcessInfo.processInfo.systemUptime) { self.writeHistory() }
            else { self.saveHistory() }
        }
    }
    /// Termination and updater barrier: include the last checkpoint and write synchronously.
    private func flushHistory() {
        checkpointTask?.cancel(); checkpointTask = nil
        flushCheckpoints()
        historySaveTask?.cancel(); historySaveTask = nil
        _ = historyWrite.take(now: ProcessInfo.processInfo.systemUptime, force: true)
        writeHistory()
        defaults.synchronize()
    }
    private func writeHistory() {
        // Include un-published checkpoints in the disk snapshot: the 2 s UI batch plus
        // the 1 s write delay must not add up to a 3 s crash recovery gap.
        let snapshot = downloadHistory.map { item in
            var item = item
            if let resume = checkpoints.pending[item.id] { item.resume = resume }
            if let resume = audioCheckpoints.pending[item.id] { item.audioResume = resume }
            return item
        }
        if let data = try? JSONEncoder().encode(snapshot) {
            defaults.set(data, forKey: "downloadHistory")
        }
    }
    private func present(_ error: Error) { alertMessage = error.localizedDescription; showAlert = true }
    private func notify(title: String) {
        guard Bundle.main.bundleIdentifier != nil else { return }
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
