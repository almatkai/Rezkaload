import Foundation

struct DownloadCacheUsage: Sendable {
    var bytes: Int64 = 0
    var unavailablePaths: [String] = []
}

/// Owns only per-job chunks and the exact hidden working files beside the output.
/// The resumable partial stays on the output volume so publication is an atomic
/// rename, including when the user chose an external drive.
struct DownloadCache: Sendable {
    let root: URL

    init(root: URL? = nil) {
        self.root = root ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Rezkaload/DownloadChunks", isDirectory: true)
    }

    func chunksDirectory(for id: UUID) -> URL {
        root.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    func workingFiles(for id: UUID, outputDirectory: URL) -> [URL] {
        ["partial", "mp4", "partial.audio"].map {
            outputDirectory.appendingPathComponent(".rezkaload-\(id.uuidString).\($0)")
        }
    }

    /// Removes the complete job cache, including a partial without a checkpoint
    /// and an interrupted conversion. Never touches a published video or sidecars.
    func remove(for id: UUID, outputDirectory: URL?) throws {
        let manager = FileManager.default
        let paths = [chunksDirectory(for: id)] + (outputDirectory.map { workingFiles(for: id, outputDirectory: $0) } ?? [])
        for url in paths {
            do { try manager.removeItem(at: url) }
            catch where Self.isMissing(error) { continue }
        }
    }

    /// Counts actual logical file sizes, including hidden partials and ready
    /// segments. Missing files are normal while downloading/removing; other I/O
    /// failures are reported so the UI never claims an unreadable cache is empty.
    func usage(additionalFiles: [URL]) -> DownloadCacheUsage {
        let manager = FileManager.default
        var usage = DownloadCacheUsage()
        var counted = Set<String>()
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        func count(_ url: URL) {
            guard counted.insert(url.standardizedFileURL.path).inserted else { return }
            do {
                let values = try url.resourceValues(forKeys: keys)
                guard values.isSymbolicLink != true, values.isRegularFile == true else { return }
                usage.bytes += Int64(values.fileSize ?? 0)
            } catch {
                if !Self.isMissing(error) { usage.unavailablePaths.append(url.path) }
            }
        }
        if manager.fileExists(atPath: root.path) {
            if let enumerator = manager.enumerator(at: root, includingPropertiesForKeys: Array(keys),
                                                   errorHandler: { url, error in
                if !Self.isMissing(error) { usage.unavailablePaths.append(url.path) }
                return true
            }) {
                for case let url as URL in enumerator {
                    // Do not follow symlinks into unrelated folders/files.
                    if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                        enumerator.skipDescendants()
                        continue
                    }
                    count(url)
                }
            } else { usage.unavailablePaths.append(root.path) }
        }
        for url in additionalFiles { count(url) }
        return usage
    }

    private static func isMissing(_ error: Error) -> Bool {
        let error = error as NSError
        return (error.domain == NSCocoaErrorDomain &&
                [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code)) ||
            (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT))
    }
}
