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
        print("APP STATE: 5 lifecycle checks passed")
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
