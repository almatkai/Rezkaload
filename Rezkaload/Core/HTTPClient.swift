import Foundation

struct HTTPDocument: Sendable {
    let data: Data
    let url: URL
    /// The charset the server named. Pages that name none are read by their
    /// `<meta charset>`, then as UTF-8 (some sites still serve windows-1251).
    var charset: String? = nil
    var text: String {
        if let name = charset ?? Self.declaredCharset(data),
           case let raw = CFStringConvertIANACharSetNameToEncoding(name as CFString),
           raw != kCFStringEncodingInvalidId {
            let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(raw))
            if encoding != .utf8, let text = String(data: data, encoding: encoding) { return text }
        }
        return String(decoding: data, as: UTF8.self)
    }

    static func declaredCharset(_ data: Data) -> String? {
        let head = String(decoding: data.prefix(4096), as: UTF8.self)
        return HTML.first("<meta\\b[^>]*charset\\s*=\\s*[\"']?([A-Za-z0-9_-]+)", in: head)
    }
}

struct HTTPClient: Sendable {
    let session: URLSession

    init(session: URLSession? = nil) {
        if let session { self.session = session }
        else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 45
            config.timeoutIntervalForResource = 180
            config.httpMaximumConnectionsPerHost = HLSDownloader.maxParallelism
            self.session = URLSession(configuration: config)
        }
    }

    static func webURL(_ value: String, relativeTo base: URL? = nil) throws -> URL {
        guard let url = URL(string: value, relativeTo: base)?.absoluteURL,
              ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil, url.user == nil, url.password == nil else {
            throw MediaFailure("Нужна корректная HTTP(S)-ссылка на страницу или .m3u8.")
        }
        return url
    }

    func request(_ url: URL, referer: URL? = nil, body: Data? = nil, timeout: TimeInterval? = nil) -> URLRequest {
        var request = URLRequest(url: url)
        if let timeout { request.timeoutInterval = timeout }
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 14_4) AppleWebKit/605.1.15 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        if let referer { request.setValue(referer.absoluteString, forHTTPHeaderField: "Referer") }
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if let host = url.host { request.setValue("\(url.scheme ?? "https")://\(host)", forHTTPHeaderField: "Origin") }
        }
        return request
    }

    private func validate(_ response: URLResponse, bytes: Int64) throws -> URL {
        guard let response = response as? HTTPURLResponse, let url = response.url else {
            throw MediaFailure("Сервер вернул некорректный ответ.")
        }
        guard (200..<300).contains(response.statusCode) else {
            throw HTTPStatusFailure(code: response.statusCode)
        }
        guard bytes > 0 else { throw MediaFailure("Сервер вернул пустой файл.") }
        // URLSession handles transport truncation. Only compare Content-Length for
        // identity bodies: automatically decompressed responses have another length.
        if response.value(forHTTPHeaderField: "Content-Encoding") == nil,
           let raw = response.value(forHTTPHeaderField: "Content-Length"),
           let expected = Int64(raw), expected != bytes {
            throw MediaFailure("Файл получен не полностью. Повторите загрузку.")
        }
        return url
    }

    func document(_ url: URL, referer: URL? = nil, body: Data? = nil, timeout: TimeInterval? = nil) async throws -> HTTPDocument {
        try Task.checkCancellation()
        let (data, response) = try await session.data(for: request(url, referer: referer, body: body, timeout: timeout))
        let finalURL: URL
        do { finalURL = try validate(response, bytes: Int64(data.count)) }
        catch var failure as HTTPStatusFailure {
            // Kept so a caller can tell a site's "are you a robot?" page from a real error.
            failure.body = String(decoding: data.prefix(256 * 1024), as: UTF8.self)
            throw failure
        }
        try Task.checkCancellation()
        return HTTPDocument(data: data, url: finalURL, charset: response.textEncodingName)
    }

    func segment(_ url: URL, referer: URL, destination: URL) async throws {
        for attempt in 0..<3 {
            try Task.checkCancellation()
            do {
                let (temporary, response) = try await session.download(for: request(url, referer: referer))
                defer { try? FileManager.default.removeItem(at: temporary) }
                let size = try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                _ = try validate(response, bytes: Int64(size))
                // No Range was requested: accepting 206 could publish only part of
                // a segment even when its returned Content-Length is self-consistent.
                if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                    throw HTTPStatusFailure(code: http.statusCode)
                }
                let mime = response.mimeType?.lowercased() ?? ""
                guard !mime.contains("text/html"), !mime.contains("json") else {
                    throw MediaFailure("Вместо видео сервер вернул страницу ошибки.")
                }
                try Task.checkCancellation()
                try FileManager.default.moveItem(at: temporary, to: destination)
                return
            } catch {
                if Task.isCancelled { throw CancellationError() }
                if let status = error as? HTTPStatusFailure,
                   status.code != 429 && !(500..<600).contains(status.code) { throw status }
                guard attempt < 2 else { throw error }
                try await Task.sleep(nanoseconds: UInt64(attempt + 1) * 1_000_000_000)
            }
        }
    }
}

struct HTTPStatusFailure: LocalizedError, Sendable {
    let code: Int
    /// The start of the error page, for documents (not segments).
    var body: String? = nil
    var errorDescription: String? {
        if code == 401 || code == 403 || code == 410 {
            return "HTTP \(code): доступ закрыт или ссылка устарела. Заново откройте карточку и выберите озвучку."
        }
        return "Сервер вернул HTTP \(code). Загрузка не завершена."
    }
}
