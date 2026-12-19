import Foundation

/// Parses the public page/configuration; it never executes remote JavaScript.
struct CinemarProvider: Sendable {
    let http: HTTPClient
    let mirrors: MirrorCache
    init(http: HTTPClient = HTTPClient(), mirrors: MirrorCache = .shared) {
        self.http = http
        self.mirrors = mirrors
    }

    /// A card without a player (a look-alike site, or a film it took down) opens the
    /// same film found on `fallbackSite`, the site that searches go to.
    func catalog(at url: URL, fallbackSite: URL? = nil) async throws -> MediaCatalog {
        if url.pathExtension.lowercased() == "m3u8" {
            return MediaCatalog(pageURL: url, embedURL: nil,
                                title: url.deletingPathExtension().lastPathComponent,
                                originalTitle: "", year: "", posterURL: nil, description: "",
                                nodes: [], directURL: url)
        }
        let page = try await pageDocument(url)
        let metadata: MediaCatalog
        do { metadata = try Self.metadata(html: page.text, url: page.url) }
        catch let missing as PlayerlessPage {
            guard let site = fallbackSite, let siteHost = site.host?.lowercased(),
                  siteHost != page.url.host?.lowercased() else { throw missing }
            // "Чикаго в огне / Пожарные Чикаго": the other site may know either name.
            var match: SearchResult?
            for name in missing.titles where match == nil {
                let results = try? await search(name, site: site)
                try Task.checkCancellation()
                match = Self.sameMedia(title: name, year: missing.year, in: results ?? [])
            }
            guard let match else { throw missing.lookedUp(.notFound(siteHost)) }
            var found: MediaCatalog
            do { found = try await catalog(at: match.url) }
            catch is PlayerlessPage { throw missing.lookedUp(.alsoWithoutPlayer(match.url.host ?? siteHost)) }
            found.foundFor = page.url
            return found
        }
        guard let embedURL = metadata.embedURL else { throw MediaFailure("Плеер не найден.") }
        let embed = try await http.document(embedURL, referer: page.url)
        let nodes = try Self.catalogNodes(html: embed.text)
        guard !nodes.isEmpty else { throw MediaFailure("Плеер не содержит доступных озвучек.") }
        return MediaCatalog(pageURL: page.url, embedURL: embed.url, title: metadata.title,
                            originalTitle: metadata.originalTitle, year: metadata.year,
                            posterURL: metadata.posterURL, description: metadata.description,
                            nodes: nodes, directURL: nil)
    }

    func pageDocument(_ url: URL) async throws -> HTTPDocument {
        guard let host = url.host else { return try await http.document(url, timeout: 15) }
        func replacingHost(_ host: String) -> URL {
            var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
            parts.host = host
            return parts.url!
        }
        if let remembered = await mirrors.host(for: host) {
            do { return try await http.document(replacingHost(remembered), timeout: 15) }
            catch {
                try Task.checkCancellation()
                guard Self.isMirrorNetworkError(error) else { throw error }
                await mirrors.set(nil, for: host)
            }
        }
        do { return try await http.document(url, timeout: 15) }
        catch {
            try Task.checkCancellation()
            guard Self.isMirrorNetworkError(error), host.split(separator: ".").count >= 3 else { throw error }
        }
        let parent = host.split(separator: ".").dropFirst().joined(separator: ".")
        do {
            let page = try await http.document(replacingHost(parent), timeout: 15)
            await mirrors.set(page.url.host, for: host)
            return page
        } catch {
            try Task.checkCancellation()
            guard Self.isMirrorNetworkError(error) else { throw error }
            throw MediaFailure("Сайт \(host) не отвечает — похоже, он заблокирован в вашей сети. Включите VPN или откройте фильм через рабочее зеркало.")
        }
    }

    static func isMirrorNetworkError(_ error: Error) -> Bool {
        guard let error = error as? URLError else { return false }
        return [.secureConnectionFailed, .timedOut, .cannotConnectToHost, .cannotFindHost,
                .dnsLookupFailed, .networkConnectionLost, .serverCertificateHasBadDate,
                .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
                .serverCertificateNotYetValid].contains(error.code)
    }

    func source(catalog: MediaCatalog, voice: CatalogNode?) async throws -> PlaybackSource {
        let masterURL: URL
        let referer = catalog.embedURL ?? catalog.pageURL
        var duration: Double?
        var subtitles: [SubtitleTrack] = []
        if let direct = catalog.directURL { masterURL = direct }
        else {
            guard let embed = catalog.embedURL, let payload = voice?.data else {
                throw MediaFailure("Выберите доступную озвучку.")
            }
            let endpoint = try HTTPClient.webURL("/api/playlist/load", relativeTo: embed)
            let document = try await http.document(endpoint, referer: embed, body: JSONEncoder().encode(payload))
            guard let object = try JSONSerialization.jsonObject(with: document.data) as? [String: Any] else {
                throw MediaFailure("Не удалось прочитать ответ плеера.")
            }
            if object["success"] as? Bool == false {
                throw MediaFailure(object["error"] as? String ?? "Плеер отказал в доступе к видео.")
            }
            let values = object["data"] as? [String: Any] ?? object
            guard let file = values["file"] as? String, !file.isEmpty else {
                throw MediaFailure("Плеер не вернул ссылку на видео.")
            }
            masterURL = try HTTPClient.webURL(file, relativeTo: embed)
            duration = (values["duration"] as? NSNumber)?.doubleValue
            subtitles = Subtitles.tracks(values["subtitle"] as? String ?? "", relativeTo: embed)
        }
        let master = try await http.document(masterURL, referer: referer)
        let qualities = try HLSParser.qualities(master.text, url: master.url)
        return PlaybackSource(qualities: qualities, duration: duration, referer: referer, subtitles: subtitles)
    }

    func search(_ query: String, site: URL) async throws -> [SearchResult] {
        let page = try await http.document(SiteSearch.url(query: query, site: site), referer: site)
        return SiteSearch.results(html: page.text, url: page.url)
    }

    static func metadata(html: String, url: URL) throws -> MediaCatalog {
        var schema: [String: Any] = [:]
        for script in HTML.matches("<script\\b[^>]*>(.*?)</script\\s*>", in: html) {
            guard let tag = HTML.first("(<script\\b[^>]*>)", in: script[0]),
                  HTML.attribute("type", in: tag)?.lowercased() == "application/ld+json",
                  let data = script[1].data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) else { continue }
            if let found = mediaSchema(object) { schema = found; break }
        }
        let iframeTags = HTML.matches("(<iframe\\b[^>]*>)", in: html).map { $0[1] }
        let iframeURLs = iframeTags.compactMap { tag -> URL? in
            for key in ["data-src", "src"] {
                if let raw = HTML.attribute(key, in: tag),
                   let value = try? HTTPClient.webURL(HTML.entities(raw), relativeTo: url),
                   isCinemar(value) { return value }
            }
            return nil
        }
        let schemaEmbed = (schema["video"] as? [String: Any])?["embedUrl"] as? String
        let embed = iframeURLs.first ?? schemaEmbed.flatMap { try? HTTPClient.webURL($0, relativeTo: url) }
        let title = HTML.first("<h1\\b[^>]*>(.*?)</h1\\s*>", in: html).map(HTML.text)
            ?? (schema["name"] as? String).map(HTML.text) ?? "Видео"
        let yearValue = schema["dateCreated"] as? String ?? ""
        let year = HTML.first("(\\d{4})", in: yearValue) ?? ""
        guard let embed, isCinemar(embed) else {
            // Some HDrezka look-alikes keep only the description: the film is named
            // like "Title (2001)" and a banner stands where the player was.
            let named = HTML.first("^(.*?)\\s*\\((\\d{4})\\)$", in: title)
            throw PlayerlessPage(title: named ?? title,
                                 year: year.isEmpty ? HTML.first("\\((\\d{4})\\)$", in: title) ?? "" : year,
                                 removed: html.range(of: "правообладател", options: .caseInsensitive) != nil
                                     && html.contains("block.png"))
        }
        let original = (schema["alternateName"] as? String).map(HTML.text)
            ?? HTML.first("<[^>]*class=[\"'][^\"']*\\baltName\\b[^\"']*[\"'][^>]*>(.*?)</", in: html).map(HTML.text) ?? ""
        let image = schema["image"] as? String ?? (schema["image"] as? [String: Any])?["url"] as? String
        let poster = image.flatMap { try? HTTPClient.webURL(HTML.entities($0), relativeTo: url) }
            ?? HTML.first("<div[^>]*class=[\"'][^\"']*\\bpostImg\\b[^\"']*[\"'][^>]*>\\s*<img[^>]*src=[\"']([^\"']+)", in: html)
                .flatMap { try? HTTPClient.webURL(HTML.entities($0), relativeTo: url) }
        return MediaCatalog(pageURL: url, embedURL: embed, title: title, originalTitle: original,
                            year: year, posterURL: poster,
                            description: HTML.text(schema["description"] as? String ?? ""), nodes: [], directURL: nil)
    }

    /// The search result for the same film: the same title, and the same year when the
    /// card names one. Sites disagree by a year now and then, so a lone title one year
    /// off still counts.
    static func sameMedia(title: String, year: String, in results: [SearchResult]) -> SearchResult? {
        let wanted = comparableTitle(title)
        guard !wanted.isEmpty else { return nil }
        let named = results.filter { comparableTitle($0.title) == wanted }
        guard let target = Int(year) else { return named.count == 1 ? named[0] : nil }
        func resultYear(_ result: SearchResult) -> Int? { HTML.first("\\b(\\d{4})\\b", in: result.info).flatMap(Int.init) }
        if let exact = named.first(where: { resultYear($0) == target }) { return exact }
        let near = named.filter { resultYear($0).map { abs($0 - target) <= 1 } ?? false }
        return near.count == 1 ? near[0] : nil
    }

    /// Letters and digits only, lowercased, with ё read as е.
    static func comparableTitle(_ title: String) -> String {
        String(String.UnicodeScalarView(title.lowercased().replacingOccurrences(of: "ё", with: "е")
            .unicodeScalars.filter(CharacterSet.alphanumerics.contains)))
    }

    private static func isCinemar(_ url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        return host == "cinemar.cc" || host.hasSuffix(".cinemar.cc")
    }

    private static func mediaSchema(_ object: Any) -> [String: Any]? {
        if let list = object as? [Any] { return list.compactMap(mediaSchema).first }
        guard let dictionary = object as? [String: Any] else { return nil }
        if dictionary["video"] != nil || dictionary["@type"] as? String == "Movie" { return dictionary }
        if let graph = dictionary["@graph"] { return mediaSchema(graph) }
        return nil
    }

    static func catalogNodes(html: String) throws -> [CatalogNode] {
        let raw = try HTML.jsonArgument(after: "Cinemar(", in: html)
        guard let config = try JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let file = config["file"] else { throw MediaFailure("Плеер изменил формат конфигурации.") }
        let data: Data
        if let encoded = file as? String {
            if encoded.hasPrefix("#2") { data = try decodeCatalog(encoded) }
            else if let plain = encoded.data(using: .utf8), encoded.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[") { data = plain }
            else { throw MediaFailure("Плеер использует неподдерживаемый формат каталога.") }
        } else { data = try JSONSerialization.data(withJSONObject: file) }
        var nodes = try JSONDecoder().decode([CatalogNode].self, from: data)
        func normalize(_ node: inout CatalogNode) throws {
            node.title = HTML.text(node.title)
            node.title2 = node.title2.map(HTML.text)
            if var children = node.folder {
                for index in children.indices { try normalize(&children[index]) }
                guard !children.isEmpty else { throw MediaFailure("Плеер содержит пустую группу серий.") }
                node.folder = children
            } else if node.data == nil {
                throw MediaFailure("Для озвучки отсутствуют данные видео.")
            }
        }
        for index in nodes.indices { try normalize(&nodes[index]) }
        return nodes
    }

    /// Current public Cinemar #2 codec (delimiter + rotations + UTF-8 base64).
    /// Opaque variant.data is passed back unchanged, not decrypted or guessed.
    static func decodeCatalog(_ encoded: String) throws -> Data {
        let bytes = Array(encoded.dropFirst(2).utf8)
        guard bytes.count > 2, let delimiterValue = Int(String(decoding: bytes.prefix(2), as: UTF8.self)),
              let delimiter = UInt8(exactly: delimiterValue) else {
            throw MediaFailure("Некорректный каталог плеера.")
        }
        var result: [UInt8] = []
        for chunk in bytes.dropFirst(2).split(separator: delimiter, omittingEmptySubsequences: false) {
            let part = Array(chunk)
            if part.count > 32 {
                guard let last = part.last, (48...57).contains(last) else {
                    throw MediaFailure("Не удалось декодировать каталог плеера.")
                }
                let rotation = Int(last - 48)
                let start = rotation * 2
                let end = part.count - rotation - 1
                guard start <= end else { throw MediaFailure("Некорректная длина каталога.") }
                result.append(contentsOf: part[start..<end])
                result.append(contentsOf: part.prefix(rotation))
            } else { result.append(contentsOf: part) }
        }
        var base64 = String(decoding: result, as: UTF8.self)
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let decoded = Data(base64Encoded: base64), decoded.count > 0 else {
            throw MediaFailure("Не удалось прочитать каталог плеера.")
        }
        return decoded
    }
}

// Small, bounded extraction of known HTML fields, not a general HTML parser.
// Structured metadata/configuration is parsed as JSON, not with regular expressions.
enum HTML {
    static func matches(_ pattern: String, in text: String) -> [[String]] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { match in
            (0..<match.numberOfRanges).map { index in
                Range(match.range(at: index), in: text).map { String(text[$0]) } ?? ""
            }
        }
    }
    static func first(_ pattern: String, in text: String) -> String? { matches(pattern, in: text).first?.dropFirst().first }
    static func attribute(_ name: String, in tag: String) -> String? {
        let name = NSRegularExpression.escapedPattern(for: name)
        guard let match = matches("(?:\\s)\(name)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s>]+))", in: tag).first else { return nil }
        return match.dropFirst().first { !$0.isEmpty }
    }
    static func text(_ value: String) -> String {
        let stripped = value.replacingOccurrences(of: "<[^>]*>", with: " ", options: .regularExpression)
        return entities(stripped).replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    static func entities(_ value: String) -> String {
        var result = value
        for match in matches("&#(x[0-9a-f]+|[0-9]+);", in: value).reversed() {
            let raw = match[1]
            let integer = raw.lowercased().hasPrefix("x") ? UInt32(raw.dropFirst(), radix: 16) : UInt32(raw)
            if let integer, let scalar = UnicodeScalar(integer) { result = result.replacingOccurrences(of: match[0], with: String(scalar)) }
        }
        for (entity, char) in [("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"), ("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&amp;", "&")] {
            result = result.replacingOccurrences(of: entity, with: char)
        }
        return result
    }
    static func jsonArgument(after marker: String, in text: String) throws -> Data {
        guard let range = text.range(of: marker) else { throw MediaFailure("Конфигурация Cinemar не найдена.") }
        let tail = text[range.upperBound...].drop(while: { $0.isWhitespace })
        guard tail.first == "{" else { throw MediaFailure("Некорректная конфигурация плеера.") }
        var depth = 0, quoted = false, escaped = false
        for index in tail.indices {
            let character = tail[index]
            if quoted {
                if escaped { escaped = false }
                else if character == "\\" { escaped = true }
                else if character == "\"" { quoted = false }
            } else if character == "\"" { quoted = true }
            else if character == "{" { depth += 1 }
            else if character == "}" {
                depth -= 1
                if depth == 0 { return Data(tail[...index].utf8) }
            }
        }
        throw MediaFailure("Конфигурация плеера получена не полностью.")
    }
}

/// Blocked page host → host where the page actually opened. The shared cache
/// survives relaunches so history items skip the blocked host's timeout.
actor MirrorCache {
    static let shared = MirrorCache(defaults: .standard)
    private let defaults: UserDefaults?
    private let key: String
    private var hosts: [String: String]

    init(defaults: UserDefaults? = nil, key: String = "mirrorHosts") {
        self.defaults = defaults
        self.key = key
        hosts = defaults?.dictionary(forKey: key) as? [String: String] ?? [:]
    }

    func host(for host: String) -> String? { hosts[host] }

    func set(_ target: String?, for host: String) {
        // A redirect back to the same host is not a mirror.
        hosts[host] = target == host ? nil : target
        defaults?.set(hosts, forKey: key)
    }
}
