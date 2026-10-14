import Foundation

// Compiled in the same module as Core/*.swift and the production ViewModel.swift.
// Uses isolated defaults/temp folders; never reads or changes the user's history.
@main
struct AppStateHarness {
    struct Failure: Error { let message: String }

    @MainActor
    static func main() async throws {
        guard let value = ProcessInfo.processInfo.environment["REZKALOAD_TEST_SERVER"], let server = URL(string: value) else {
            throw Failure(message: "Set REZKALOAD_TEST_SERVER to the local fixture server")
        }
        try await testTerminalRemoval(server: server)
        try await testActiveRemoval(server: server)
        try await testSuccessfulPublication(server: server)
        try await testMP4Publication(server: server)
        try await testCleanupFailureKeepsRecord(server: server)
        try await testBulkSelectionAndRemoval(server: server)
        try await testLiveQueueAndLimits(server: server)
        try await testPriorityPauseAndUpdateBarrier(server: server)
        try await testLivePerJobRequests(server: server)
        try await testLostCacheAndTerminalFailure(server: server)
        print("APP STATE: 10 lifecycle checks passed")
    }

    static func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw Failure(message: message) }
    }

    @MainActor
    static func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw Failure(message: "Timed out waiting for app state")
    }

    static func spec(_ server: URL, path: String, title: String) -> DownloadSpec {
        DownloadSpec(pageURL: URL(string: path, relativeTo: server)!.absoluteURL,
                     title: title, year: "", folderTitles: [], voiceTitle: nil, qualityHeight: 0,
                     format: .ts, subtitles: false, seriesFolders: false)
    }

    static func sandbox() throws -> (base: URL, output: URL, cache: DownloadCache, defaults: UserDefaults, suite: String) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let output = base.appendingPathComponent("output")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let suite = "Rezkaload-Tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(OutputFormat.ts.rawValue, forKey: "outputFormat")
        defaults.set(false, forKey: "subtitles")
        defaults.set(false, forKey: "seriesFolders")
        defaults.set(2, forKey: "parallelism")
        defaults.set(1, forKey: "maxConcurrent")
        return (base, output, DownloadCache(root: base.appendingPathComponent("chunks")), defaults, suite)
    }

    @MainActor
    static func testTerminalRemoval(server: URL) async throws {
        let env = try sandbox()
        defer { env.defaults.removePersistentDomain(forName: env.suite); try? FileManager.default.removeItem(at: env.base) }
        let published = env.output.appendingPathComponent("Keep.mp4")
        try Data(count: 100).write(to: published)
        var records: [DownloadItem] = []
        for status in [DownloadItem.DownloadStatus.cancelled, .paused, .failed, .queued, .completed] {
            var item = DownloadItem(spec: spec(server, path: "/cancel.m3u8", title: status.rawValue), directoryURL: env.output, position: 0)
            item.directoryBookmark = nil
            item.status = status
            if status == .completed { item.filePath = published }
            // In particular, deletion must work without a saved ResumeState.
            let files = env.cache.workingFiles(for: item.id, outputDirectory: env.output)
            try Data(count: 20).write(to: files[0])
            try Data(count: 7).write(to: files[1])
            let scratch = env.cache.chunksDirectory(for: item.id)
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            try Data(count: 10).write(to: scratch.appendingPathComponent("ready.ts"))
            records.append(item)
        }
        env.defaults.set(try JSONEncoder().encode(records), forKey: "downloadHistory")
        let vm = DownloadViewModel(defaults: env.defaults, cache: env.cache, automaticallyStart: false)
        await vm.refreshCacheUsage()
        try require(vm.cacheBytes == 185, "Cache must count actual chunks/partials/conversions, not published video")
        for item in records { vm.remove(item) }
        try await wait { vm.downloadHistory.isEmpty && vm.removingIDs.isEmpty }
        await vm.refreshCacheUsage()
        try require(vm.cacheBytes == 0, "Removing terminal jobs must empty their cache")
        try require(FileManager.default.fileExists(atPath: published.path), "Record-only removal must preserve completed video")
        let remainingFiles = try FileManager.default.contentsOfDirectory(atPath: env.output.path)
        try require(remainingFiles == ["Keep.mp4"], "Working files must be gone")
        print("PASS: cancelled/paused/failed/queued removal, legacy partials, published-file preservation")
    }

    @MainActor
    static func testActiveRemoval(server: URL) async throws {
        let env = try sandbox()
        defer { env.defaults.removePersistentDomain(forName: env.suite); try? FileManager.default.removeItem(at: env.base) }
        let vm = DownloadViewModel(defaults: env.defaults, cache: env.cache)
        vm.enqueue([spec(server, path: "/delete-active.m3u8", title: "Active")], catalog: nil, directory: env.output)
        try await wait { vm.downloadHistory.first?.resume?.segmentsDone == 1 }
        let item = vm.downloadHistory[0]
        await vm.refreshCacheUsage()
        try require(vm.cacheBytes >= 376, "Active partial must appear in the cache")
        vm.remove(item, deleteData: true)
        // A concurrent priority/queue change must not restart a deleting job.
        vm.maxConcurrent = 2
        vm.resume(item)
        try await wait { vm.downloadHistory.isEmpty && vm.removingIDs.isEmpty }
        await vm.refreshCacheUsage()
        try require(vm.cacheBytes == 0, "Active removal must await the writer/requests then clear all data")
        let files = try FileManager.default.contentsOfDirectory(atPath: env.output.path)
        try require(files.isEmpty, "Cancelled removal must not publish or leave a partial")
        try await Task.sleep(nanoseconds: 300_000_000)
        try require(vm.downloadHistory.isEmpty, "Late progress must not recreate a removed record")
        print("PASS: removing an active job waits for cancellation and leaves no chunks/partial")
    }

    @MainActor
    static func testSuccessfulPublication(server: URL) async throws {
        let env = try sandbox()
        defer { env.defaults.removePersistentDomain(forName: env.suite); try? FileManager.default.removeItem(at: env.base) }
        let vm = DownloadViewModel(defaults: env.defaults, cache: env.cache)
        vm.enqueue([spec(server, path: "/cdn/media-v1-a4.m3u8", title: "Complete")], catalog: nil, directory: env.output)
        try await wait { vm.downloadHistory.first?.status == .completed }
        let item = vm.downloadHistory[0]
        try require(item.filePath?.deletingLastPathComponent().resolvingSymlinksInPath().path == env.output.resolvingSymlinksInPath().path,
                    "Published file belongs in the selected directory")
        let data = try Data(contentsOf: item.filePath!)
        try require(data.count == 752, "Publication must contain every ordered segment")
        try require(item.resume == nil, "Completed job must not keep a checkpoint")
        await vm.refreshCacheUsage()
        try require(vm.cacheBytes == 0, "Completed job must leave zero cache bytes")
        try require(!FileManager.default.fileExists(atPath: env.cache.chunksDirectory(for: item.id).path), "Completed scratch workspace must be removed")
        let files = try FileManager.default.contentsOfDirectory(atPath: env.output.path)
        try require(files.count == 1 && files.first?.hasSuffix(".ts") == true, "Only the published video may remain")
        print("PASS: completion publishes to the chosen folder and clears scratch/working files")
    }

    @MainActor
    static func testMP4Publication(server: URL) async throws {
        let env = try sandbox()
        defer { env.defaults.removePersistentDomain(forName: env.suite); try? FileManager.default.removeItem(at: env.base) }
        env.defaults.set(OutputFormat.mp4.rawValue, forKey: "outputFormat")
        let vm = DownloadViewModel(defaults: env.defaults, cache: env.cache)
        vm.enqueue([spec(server, path: "/sample.m3u8", title: "Converted")], catalog: nil, directory: env.output)
        try await wait { vm.downloadHistory.first?.status == .completed }
        let item = vm.downloadHistory[0]
        try require(item.filePath?.pathExtension == "mp4", "Real MPEG-TS fixture must finish as MP4, not fallback")
        let files = try FileManager.default.contentsOfDirectory(atPath: env.output.path)
        try require(files.count == 1 && files.first?.hasSuffix(".mp4") == true, "Conversion must leave only the final MP4")
        await vm.refreshCacheUsage()
        try require(vm.cacheBytes == 0, "MP4 completion must clean chunks, source partial and converted working file")
        print("PASS: MP4 completion clears both source and conversion working files")
    }

    @MainActor
    static func testBulkSelectionAndRemoval(server: URL) async throws {
        let env = try sandbox()
        defer { env.defaults.removePersistentDomain(forName: env.suite); try? FileManager.default.removeItem(at: env.base) }
        let video = env.output.appendingPathComponent("Keep.ts")
        try Data(count: 100).write(to: video)
        var records: [DownloadItem] = []
        for (index, status) in [DownloadItem.DownloadStatus.completed, .paused, .failed].enumerated() {
            var item = DownloadItem(spec: spec(server, path: "/queue-long.m3u8", title: "Bulk\(index)"), directoryURL: env.output, position: Double(index))
            item.directoryBookmark = nil; item.status = status
            if status == .completed { item.filePath = video }
            else { try Data(count: 50).write(to: env.output.appendingPathComponent(item.partialName)) }
            records.append(item)
        }
        env.defaults.set(try JSONEncoder().encode(records), forKey: "downloadHistory")
        let vm = DownloadViewModel(defaults: env.defaults, cache: env.cache, automaticallyStart: false)
        vm.selectAll(true)
        try require(vm.selectedItems.count == 3, "All statuses must be selectable")
        try require(vm.watchableSelection.count == 1, "Only completed videos should be marked watched")
        vm.markSelectionWatched(true)
        try require(vm.downloadHistory[0].watched == true && vm.downloadHistory[1].watched == nil, "Selection must not become watched state")
        vm.markSelectionWatched(false)
        try require(vm.downloadHistory[0].watched == nil && vm.selectedItems.count == 3, "Unwatching must preserve selection")
        vm.selectAll(false)
        try require(vm.selectedItems.isEmpty, "Deselect all must clear selection")
        vm.selectAll(true)
        vm.removeItems(vm.selectedItems, deleteData: false)
        try await wait { vm.downloadHistory.isEmpty && vm.removingIDs.isEmpty }
        try require(FileManager.default.fileExists(atPath: video.path), "Bulk record-only deletion must preserve completed video")
        await vm.refreshCacheUsage()
        try require(vm.cacheBytes == 0, "Bulk deletion must clear all unfinished data")
        print("PASS: independent multi-selection, bulk watched/unwatched, mixed-status deletion")
    }

    @MainActor
    static func testLiveQueueAndLimits(server: URL) async throws {
        let env = try sandbox()
        defer { env.defaults.removePersistentDomain(forName: env.suite); try? FileManager.default.removeItem(at: env.base) }
        let vm = DownloadViewModel(defaults: env.defaults, cache: env.cache)
        vm.enqueue([spec(server, path: "/queue-long.m3u8", title: "First"),
                    spec(server, path: "/queue-long.m3u8", title: "Priority")], catalog: nil, directory: env.output)
        let first = vm.downloadHistory.first { $0.movieName.hasPrefix("First") }!
        let priority = vm.downloadHistory.first { $0.movieName.hasPrefix("Priority") }!
        func current(_ item: DownloadItem) -> DownloadItem { vm.downloadHistory.first { $0.id == item.id }! }
        try await wait { (current(first).resume?.segmentsDone ?? 0) >= 2 }
        let checkpoint = current(first).resume!
        vm.moveToFront(priority)
        try await wait { current(priority).status == .downloading && current(first).status == .queued }
        try require((current(first).resume?.segmentsDone ?? 0) >= checkpoint.segmentsDone, "Preemption must preserve the checkpoint")
        vm.setParallelism(1, for: priority)
        vm.parallelism = 8
        try require(vm.parallelism(for: current(priority)) == 1 && vm.parallelism(for: current(first)) == 8, "Job override must be independent of defaults")
        vm.maxConcurrent = 2
        try await wait { vm.downloadHistory.filter { $0.status == .downloading }.count == 2 }
        vm.maxConcurrent = 1
        try await wait { current(priority).status == .downloading && current(first).status == .queued }
        try await wait { current(priority).status == .completed }
        try await wait { current(first).status == .completed }
        for item in vm.downloadHistory {
            let bytes = try Data(contentsOf: item.filePath!)
            try require(bytes.count == 30 * 376, "Yield/resume must not duplicate or lose segments")
            for index in 0..<30 { try require(bytes[index * 376 + 1] == UInt8(index), "Resumed output must stay ordered") }
        }
        let saved = try JSONDecoder().decode([DownloadItem].self, from: env.defaults.data(forKey: "downloadHistory")!)
        try require(saved.first { $0.id == priority.id }?.parallelism == 1, "Per-job limits must persist")
        print("PASS: priority preempts live, changing simultaneous videos drains safely, overrides persist, exact ordered output")
    }

    @MainActor
    static func testPriorityPauseAndUpdateBarrier(server: URL) async throws {
        let env = try sandbox()
        defer { env.defaults.removePersistentDomain(forName: env.suite); try? FileManager.default.removeItem(at: env.base) }
        let vm = DownloadViewModel(defaults: env.defaults, cache: env.cache)
        vm.enqueue([spec(server, path: "/queue-long.m3u8", title: "A"),
                    spec(server, path: "/queue-long.m3u8", title: "B")], catalog: nil, directory: env.output)
        let a = vm.downloadHistory.first { $0.movieName.hasPrefix("A") }!
        let b = vm.downloadHistory.first { $0.movieName.hasPrefix("B") }!
        try await wait { (vm.downloadHistory.first { $0.id == a.id }?.resume?.segmentsDone ?? 0) > 0 }
        vm.moveToFront(b)
        vm.pause(a) // Manual pause wins over an in-flight priority yield.
        try await wait { vm.downloadHistory.first { $0.id == a.id }?.status == .paused && vm.downloadHistory.first { $0.id == b.id }?.status == .downloading }
        await vm.prepareForAppUpdate()
        vm.moveToFront(a)
        vm.maxConcurrent = 4
        try await Task.sleep(nanoseconds: 200_000_000)
        try require(!vm.downloadHistory.contains { $0.status == .downloading }, "Priority/concurrency changes cannot cross the update termination barrier")
        try require(vm.downloadHistory.first { $0.id == a.id }?.status == .paused, "Previously paused job must stay paused after preparing update")
        vm.removeItems(vm.downloadHistory, deleteData: true)
        try await wait { vm.downloadHistory.isEmpty && vm.removingIDs.isEmpty }
        print("PASS: manual pause wins over priority yield, update preparation blocks restarts, bulk deletion drains jobs")
    }

    @MainActor
    static func testLivePerJobRequests(server: URL) async throws {
        let env = try sandbox()
        defer { env.defaults.removePersistentDomain(forName: env.suite); try? FileManager.default.removeItem(at: env.base) }
        env.defaults.set(1, forKey: "parallelism")
        let vm = DownloadViewModel(defaults: env.defaults, cache: env.cache)
        let token = UUID().uuidString
        vm.enqueue([spec(server, path: "/dynamic/\(token).m3u8", title: "Live")], catalog: nil, directory: env.output)
        let item = vm.downloadHistory[0]
        try await wait { (vm.downloadHistory.first?.resume?.segmentsDone ?? 0) >= 3 }
        vm.setParallelism(4, for: item)
        try await wait { (vm.downloadHistory.first?.resume?.segmentsDone ?? 0) >= 12 }
        vm.setParallelism(1, for: item)
        try await wait { vm.downloadHistory.first?.status == .completed }
        let stats = try await HTTPClient().document(URL(string: "/stats/\(token)", relativeTo: server)!.absoluteURL)
        let json = try JSONSerialization.jsonObject(with: stats.data) as! [String: Any]
        let starts = json["starts"] as! [[String: Int]]
        try require(starts.count == 40, "Live per-job changes must not restart or duplicate segments")
        try require(starts.contains { ($0["active"] ?? 0) > 1 }, "Per-job edit must change the actual running downloader")
        try require(starts.filter { ($0["index"] ?? 0) >= 28 }.allSatisfy { $0["active"] == 1 }, "Per-job decrease must affect actual later requests")
        print("PASS: production ViewModel per-video stream edits affect running requests without restart")
    }

    @MainActor
    static func testLostCacheAndTerminalFailure(server: URL) async throws {
        let env = try sandbox()
        defer { env.defaults.removePersistentDomain(forName: env.suite); try? FileManager.default.removeItem(at: env.base) }
        var paused = DownloadItem(spec: spec(server, path: "/cdn/media-v1-a4.m3u8", title: "Lost"), directoryURL: env.output, position: 1)
        paused.directoryBookmark = nil; paused.status = .paused; paused.progress = 50
        let document = try await HTTPClient().document(paused.spec!.pageURL)
        paused.resume = ResumeState(fingerprint: try HLSParser.media(document.text, url: document.url).fingerprint,
                                    segmentsDone: 1, bytesDone: 376)
        let partial = env.output.appendingPathComponent(paused.partialName)
        try (Data([0x47, 9]) + Data(count: 186) + Data([0x47, 9]) + Data(count: 186)).write(to: partial)
        env.defaults.set(try JSONEncoder().encode([paused]), forKey: "downloadHistory")
        let vm = DownloadViewModel(defaults: env.defaults, cache: env.cache, automaticallyStart: false)
        await vm.refreshCacheUsage()
        try require(vm.downloadHistory[0].displayState == .paused, "A valid paused checkpoint must show pause")
        try FileManager.default.removeItem(at: partial)
        await vm.refreshCacheUsage()
        try require(vm.downloadHistory[0].displayState == .restartRequired, "Deleted cache must show restart, not promise continuation")
        vm.resume(vm.downloadHistory[0])
        try require(vm.downloadHistory[0].progress == 0 && vm.downloadHistory[0].resume == nil, "Restart must discard the stale progress/checkpoint immediately")
        try await wait { vm.downloadHistory[0].status == .completed }
        let restarted = try Data(contentsOf: vm.downloadHistory[0].filePath!)
        try require(restarted.count == 752 && restarted[1] == 1, "Lost-cache restart must fetch the whole video from the start")
        vm.enqueue([spec(server, path: "/failure.m3u8", title: "Terminal")], catalog: nil, directory: env.output)
        try await wait { vm.downloadHistory.first { $0.movieName.hasPrefix("Terminal") }?.status == .failed }
        let failed = vm.downloadHistory.first { $0.movieName.hasPrefix("Terminal") }!
        try require(failed.displayState == .unavailable, "A permanent missing source must show a full error")
        vm.resume(failed); vm.moveToFront(failed)
        try await Task.sleep(nanoseconds: 100_000_000)
        try require(vm.downloadHistory.first { $0.id == failed.id }?.status == .failed, "Terminal failure must not be silently resumed or prioritized")
        print("PASS: initial pause state, deleted-cache restart with zero stale progress, terminal error blocks continuation")
    }

    @MainActor
    static func testCleanupFailureKeepsRecord(server: URL) async throws {
        let env = try sandbox()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: env.output.path)
            env.defaults.removePersistentDomain(forName: env.suite)
            try? FileManager.default.removeItem(at: env.base)
        }
        var item = DownloadItem(spec: spec(server, path: "/cancel.m3u8", title: "Locked"), directoryURL: env.output, position: 0)
        item.status = .cancelled; item.directoryBookmark = nil
        try Data(count: 20).write(to: env.cache.workingFiles(for: item.id, outputDirectory: env.output)[0])
        env.defaults.set(try JSONEncoder().encode([item]), forKey: "downloadHistory")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: env.output.path)
        let vm = DownloadViewModel(defaults: env.defaults, cache: env.cache, automaticallyStart: false)
        vm.remove(item)
        try await wait { vm.removingIDs.isEmpty }
        try require(vm.downloadHistory.count == 1 && vm.showAlert, "Cleanup failure must preserve the record and report an error")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: env.output.path)
        vm.remove(item)
        try await wait { vm.downloadHistory.isEmpty && vm.removingIDs.isEmpty }
        print("PASS: cleanup failure is visible and deletion can be retried")
    }
}
