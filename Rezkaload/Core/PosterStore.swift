import Foundation

/// Covers for the downloads list, kept on disk so they show offline and
/// after the site changes its image links.
struct PosterStore: Sendable {
    let directory: URL

    init(directory: URL? = nil) {
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Posters", isDirectory: true)
    }

    /// Stable per image link: episodes of one series share a single file.
    func file(for url: URL) -> URL {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in url.absoluteString.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
        return directory.appendingPathComponent(String(hash, radix: 16) + ".image")
    }

    /// The saved file, downloading it first when needed.
    func fetch(_ url: URL, referer: URL, http: HTTPClient) async throws -> URL {
        let manager = FileManager.default
        let target = file(for: url)
        if manager.fileExists(atPath: target.path) { return target }
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".\(UUID().uuidString).part")
        defer { try? manager.removeItem(at: temporary) }
        try await http.segment(url, referer: referer, destination: temporary)
        guard Self.isImage(temporary) else { throw MediaFailure("Обложка не является изображением.") }
        do { try manager.moveItem(at: temporary, to: target) }
        catch where manager.fileExists(atPath: target.path) {} // A parallel fetch saved it first.
        return target
    }

    /// JPEG, PNG, GIF or WebP by signature: an error page must not become a cover.
    static func isImage(_ url: URL) -> Bool {
        guard let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        let bytes = Array((try? file.read(upToCount: 12)) ?? Data())
        guard bytes.count >= 4 else { return false }
        if bytes.starts(with: [0xFF, 0xD8, 0xFF]) || bytes.starts(with: [0x89, 0x50, 0x4E, 0x47])
            || bytes.starts(with: Array("GIF8".utf8)) { return true }
        return bytes.count == 12 && bytes.starts(with: Array("RIFF".utf8)) && Array(bytes[8..<12]) == Array("WEBP".utf8)
    }
}
