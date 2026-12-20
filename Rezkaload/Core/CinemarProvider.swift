import Foundation

/// Parses the public page/configuration; it never executes remote JavaScript.
struct CinemarProvider: Sendable {
    /// Opens a page in a real browser engine and returns its HTML once the site's
    /// "are you a robot?" check has passed (the app may show it so the user can click).
    typealias Browser = @Sendable (URL) async throws -> HTTPDocument

    let http: HTTPClient
    let mirrors: MirrorCache
    let browser: Browser?
    init(http: HTTPClient = HTTPClient(), mirrors: MirrorCache = .shared, browser: Browser? = nil) {
        self.http = http
        self.mirrors = mirrors
        self.browser = browser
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
        if CollapsEmbed.accepts(url) {
            let embed = try await http.document(url)
            let config = CollapsEmbed.accepts(embed.url) ? try? CollapsEmbed(html: embed.text, url: embed.url) : nil
            guard let config, !config.nodes.isEmpty else {
                throw PlayerlessPage(title: config?.title ?? "Видео", year: "", removed: config?.blocked == true)
            }
            return MediaCatalog(pageURL: url, embedURL: embed.url, title: config.title, originalTitle: "", year: "",
                                posterURL: nil, description: "", nodes: config.nodes, directURL: nil)
        }
        let page = try await pageDocument(url)
        let (metadata, missing) = Self.cardMetadata(html: page.text, url: page.url)
        guard let embedURL = metadata.embedURL else { return try await fallback(missing, from: page.url, site: fallbackSite) }
        if CollapsEmbed.accepts(embedURL) {
            let config: CollapsEmbed?
            do {
                let embed = try await http.document(embedURL, referer: page.url)
                config = CollapsEmbed.accepts(embed.url) ? try CollapsEmbed(html: embed.text, url: embed.url) : nil
                if let config, !config.nodes.isEmpty {
                    return MediaCatalog(pageURL: page.url, embedURL: embed.url,
                                        title: metadata.title.isEmpty ? config.title : metadata.title,
                                        originalTitle: metadata.originalTitle, year: metadata.year,
                                        posterURL: metadata.posterURL, description: metadata.description,
                                        nodes: config.nodes, directURL: nil)
                }
            } catch {
                try Task.checkCancellation()
                return try await fallback(missing, from: page.url, site: fallbackSite)
            }
            var unavailable = missing
            if config?.blocked == true { unavailable.removed = true }
            return try await fallback(unavailable, from: page.url, site: fallbackSite)
        }
        let embed = try await http.document(embedURL, referer: page.url)
        let nodes = try Self.catalogNodes(html: embed.text)
        guard !nodes.isEmpty else { throw MediaFailure("Плеер не содержит доступных озвучек.") }
        return MediaCatalog(pageURL: page.url, embedURL: embed.url, title: metadata.title,
                            originalTitle: metadata.originalTitle, year: metadata.year,
                            posterURL: metadata.posterURL, description: metadata.description,
                            nodes: nodes, directURL: nil)
    }

    private func fallback(_ missing: PlayerlessPage, from page: URL, site: URL?) async throws -> MediaCatalog {
        guard let site, let siteHost = site.host?.lowercased(), siteHost != page.host?.lowercased() else { throw missing }
        var found = try await lookUp(missing, site: site, siteHost: siteHost)
        found.foundFor = page
        return found
    }

    /// The same film on `site`. Tried in order, each name of the card first:
    /// the same name and year; a close name ("Человек Паук 4: Новый день" for
    /// "Человек-паук: Новый день") with the same year; and a search by the original
    /// name, kept only if the found card names the same original.
    private func lookUp(_ missing: PlayerlessPage, site: URL, siteHost: String) async throws -> MediaCatalog {
        var searched: [String: [SearchResult]] = [:]
        func results(_ name: String) async throws -> [SearchResult] {
            if let known = searched[name] { return known }
            let found = (try? await search(name, site: site)) ?? []
            try Task.checkCancellation()
            searched[name] = found
            return found
        }
        var withoutPlayer: String?
        func open(_ match: SearchResult) async throws -> MediaCatalog? {
            do { return try await catalog(at: match.url) }
            catch is PlayerlessPage { withoutPlayer = match.url.host ?? siteHost; return nil }
        }
        for name in missing.titles {
            if let match = Self.sameMedia(title: name, year: missing.year, in: try await results(name)) {
                if let found = try await open(match) { return found }
                throw missing.lookedUp(.alsoWithoutPlayer(withoutPlayer ?? siteHost))
            }
        }
        for name in missing.titles {
            if let match = Self.similarMedia(title: name, year: missing.year, in: try await results(name)) {
                if let found = try await open(match) { return found }
                throw missing.lookedUp(.alsoWithoutPlayer(withoutPlayer ?? siteHost))
            }
        }
        let original = Self.comparableTitle(missing.originalTitle)
        if !original.isEmpty, let target = Int(missing.year) {
            let candidates = try await results(missing.originalTitle)
                .filter { Self.year(of: $0) == target }.prefix(3)
            for candidate in candidates {
                if let found = try await open(candidate), Self.comparableTitle(found.originalTitle) == original {
                    return found
                }
            }
        }
        if let host = withoutPlayer { throw missing.lookedUp(.alsoWithoutPlayer(host)) }
        throw missing.lookedUp(.notFound(siteHost))
    }

    /// A page, through the browser when the site answers with a robot check.
    func page(_ url: URL, timeout: TimeInterval) async throws -> HTTPDocument {
        let document: HTTPDocument
        do { document = try await http.document(url, timeout: timeout) }
        catch let failure as HTTPStatusFailure where BotCheck.isCheck(failure.body ?? "", status: failure.code) {
            return try await passCheck(url)
        }
        guard BotCheck.isCheck(document.text, status: 200) else { return document }
        return try await passCheck(url)
    }

    private func passCheck(_ url: URL) async throws -> HTTPDocument {
        guard let browser else {
            throw MediaFailure("Сайт \(url.host ?? "") проверяет, что вы не робот, и не пускает приложение.")
        }
        return try await browser(url)
    }

    func pageDocument(_ url: URL) async throws -> HTTPDocument {
        guard let host = url.host else { return try await page(url, timeout: 15) }
        func replacingHost(_ host: String) -> URL {
            var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
            parts.host = host
            return parts.url!
        }
        if let remembered = await mirrors.host(for: host) {
            do { return try await page(replacingHost(remembered), timeout: 15) }
            catch {
                try Task.checkCancellation()
                guard Self.isMirrorNetworkError(error) else { throw error }
                await mirrors.set(nil, for: host)
            }
        }
        do { return try await page(url, timeout: 15) }
        catch {
            try Task.checkCancellation()
            guard Self.isMirrorNetworkError(error), host.split(separator: ".").count >= 3 else { throw error }
        }
        let parent = host.split(separator: ".").dropFirst().joined(separator: ".")
        do {
            let found = try await page(replacingHost(parent), timeout: 15)
            await mirrors.set(found.url.host, for: host)
            return found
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
            if CollapsEmbed.accepts(embed) {
                let rendition = try JSONDecoder().decode(CollapsEmbed.Voice.self, from: Data(payload.utf8))
                let master = try await http.document(rendition.hls, referer: embed)
                let qualities = try HLSParser.qualities(master.text, url: master.url, audioOrder: rendition.audio)
                return PlaybackSource(qualities: qualities, duration: rendition.duration, referer: embed, subtitles: rendition.subtitles)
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
        let found = try await http.document(SiteSearch.url(query: query, site: site), referer: site)
        return SiteSearch.results(html: found.text, url: found.url)
    }

    static func metadata(html: String, url: URL) throws -> MediaCatalog {
        let (catalog, missing) = cardMetadata(html: html, url: url)
        guard catalog.embedURL != nil else { throw missing }
        return catalog
    }

    private static func cardMetadata(html: String, url: URL) -> (MediaCatalog, PlayerlessPage) {
        var schema: [String: Any] = [:]
        for script in HTML.matches("<script\\b[^>]*>(.*?)</script\\s*>", in: html) {
            guard let tag = HTML.first("(<script\\b[^>]*>)", in: script[0]),
                  HTML.attribute("type", in: tag)?.lowercased() == "application/ld+json",
                  let data = script[1].data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) else { continue }
            if let found = mediaSchema(object) { schema = found; break }
        }
        let iframeTags = HTML.matches("(<iframe\\b[^>]*>)", in: html).map { $0[1] }
        let iframeURLs = iframeTags.flatMap { tag in
            ["data-src", "src"].compactMap { HTML.attribute($0, in: tag) }
                .compactMap { try? HTTPClient.webURL(HTML.entities($0), relativeTo: url) }
        }
        let schemaEmbed = ((schema["video"] as? [String: Any])?["embedUrl"] as? String)
            .flatMap { try? HTTPClient.webURL($0, relativeTo: url) }
        let embed = iframeURLs.first(where: isCinemar) ?? schemaEmbed.flatMap { isCinemar($0) ? $0 : nil }
            ?? iframeURLs.first(where: CollapsEmbed.accepts)
        let heading = HTML.first("<h1\\b[^>]*>(.*?)</h1\\s*>", in: html).map(HTML.text)
            ?? (schema["name"] as? String).map(HTML.text) ?? ""
        // Kinogo-style cards name the film "Title (2026)"; the year is shown on its own.
        let title = cardName(heading).isEmpty ? heading : cardName(heading)
        let year = cardYear(html: html, heading: heading, schema: schema)
        // Keep the card's search names even if its embed later proves unusable.
        var names: [String] = []
        for raw in [heading, HTML.first("<meta\\b[^>]*property=[\"']og:title[\"'][^>]*content=[\"']([^\"']*)", in: html) ?? "",
                    (schema["name"] as? String) ?? ""] {
            let name = cardName(HTML.text(raw))
            if !name.isEmpty, !names.contains(where: { comparableTitle($0) == comparableTitle(name) }) { names.append(name) }
        }
        let searchOriginal = originalName(html: html, schema: schema)
            .flatMap { name in names.contains { comparableTitle($0) == comparableTitle(name) } ? nil : name }
        let missing = PlayerlessPage(title: names.first ?? (title.isEmpty ? "Видео" : title), year: year,
                                     removed: html.range(of: "правообладател", options: .caseInsensitive) != nil
                                        && html.contains("block.png"),
                                     otherNames: Array(names.dropFirst()), originalTitle: searchOriginal ?? "")
        let original = (schema["alternateName"] as? String).map(HTML.text)
            ?? HTML.first("<[^>]*class=[\"'][^\"']*\\baltName\\b[^\"']*[\"'][^>]*>(.*?)</", in: html).map(HTML.text) ?? ""
        let image = schema["image"] as? String ?? (schema["image"] as? [String: Any])?["url"] as? String
        let poster = image.flatMap { try? HTTPClient.webURL(HTML.entities($0), relativeTo: url) }
            ?? HTML.first("<div[^>]*class=[\"'][^\"']*\\bpostImg\\b[^\"']*[\"'][^>]*>\\s*<img[^>]*src=[\"']([^\"']+)", in: html)
                .flatMap { try? HTTPClient.webURL(HTML.entities($0), relativeTo: url) }
        let cardTitle = title.isEmpty ? (names.first ?? (embed.map(CollapsEmbed.accepts) == true ? "" : "Видео")) : title
        return (MediaCatalog(pageURL: url, embedURL: embed, title: cardTitle, originalTitle: original,
                             year: year, posterURL: poster,
                             description: HTML.text(schema["description"] as? String ?? ""), nodes: [], directURL: nil), missing)
    }

    /// A card's film name without what sites add to it: "(2026)", "38 сезон 11 серия",
    /// "смотреть онлайн бесплатно…".
    static func cardName(_ value: String) -> String {
        var name = value
        for pattern in ["(?i)\\s*смотреть\\s+онлайн.*$", "(?i)\\s*\\d+\\s*сезон\\b.*$",
                        "\\s*\\(\\d{4}(?:\\s*[-–]\\s*(?:\\d{4}|\\.{3}|…))?\\)\\s*$", "\\s+(?:19|20)\\d{2}\\s*$"] {
            name = name.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        return name.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "-–—:|,")))
    }

    /// The release year, wherever the card puts it.
    static func cardYear(html: String, heading: String, schema: [String: Any]) -> String {
        let yearPattern = "\\b((?:19|20)\\d{2})\\b"
        let candidates: [String?] = [
            schema["dateCreated"] as? String,
            HTML.first("itemprop=[\"']dateCreated[\"'][^>]*>([^<]*)", in: html),
            HTML.first("Год(?:\\s+(?:выпуска|выхода))?\\s*:(.{0,240})", in: html).map(HTML.text),
            HTML.first("<[^>]*class=[\"'][^\"']*__year\\b[^\"']*[\"'][^>]*>(.{0,400}?)</div", in: html).map(HTML.text),
            HTML.first("\\((\\d{4})\\)\\s*$", in: heading),
            HTML.first("<title[^>]*>[^<]*\\(((?:19|20)\\d{2})\\)", in: html),
        ]
        for value in candidates.compactMap({ $0 }) {
            if let year = HTML.first(yearPattern, in: value) { return year }
        }
        return ""
    }

    /// The card's original (foreign) name, when it shows one.
    static func originalName(html: String, schema: [String: Any]) -> String? {
        let candidates: [String?] = [
            schema["alternateName"] as? String,
            HTML.first("<[^>]*itemprop=[\"']alternateName[\"'][^>]*>(.*?)</", in: html),
            HTML.first("<[^>]*class=[\"'][^\"']*\\b(?:altName|[a-z_-]*original-title)\\b[^\"']*[\"'][^>]*>(.*?)</", in: html),
            HTML.first("(?:Зарубежное|Оригинальное)\\s+название\\s*:((?:\\s*<[^>]+>)*[^<]*)", in: html),
            HTML.first(">\\s*Название\\s*:\\s*<[^>]+>(?:\\s*<[^>]+>)*([^<]*)", in: html),
        ]
        for value in candidates.compactMap({ $0 }) {
            let name = HTML.text(value)
            guard !name.isEmpty, name.count <= 200,
                  !["отсутствует", "нет", "-", "—", "null"].contains(name.lowercased()) else { continue }
            return name
        }
        return nil
    }

    /// The search result for the same film: the same title, and the same year when the
    /// card names one. Sites disagree by a year now and then, so a lone title one year
    /// off still counts.
    static func sameMedia(title: String, year: String, in results: [SearchResult]) -> SearchResult? {
        let wanted = comparableTitle(title)
        guard !wanted.isEmpty else { return nil }
        let named = results.filter { comparableTitle($0.title) == wanted }
        guard let target = Int(year) else { return named.count == 1 ? named[0] : nil }
        if let exact = named.first(where: { Self.year(of: $0) == target }) { return exact }
        let near = named.filter { Self.year(of: $0).map { abs($0 - target) <= 1 } ?? false }
        return near.count == 1 ? near[0] : nil
    }

    /// A close name with the same year, when only one result is that close: the words
    /// match once numbers are left out ("Человек Паук 4: Новый день" and "Человек-паук:
    /// Новый день"), or all words of a name of two or more words are in the other.
    static func similarMedia(title: String, year: String, in results: [SearchResult]) -> SearchResult? {
        guard let target = Int(year) else { return nil }
        let wanted = words(title)
        guard !wanted.isEmpty else { return nil }
        let close = results.filter { result in
            guard self.year(of: result) == target else { return false }
            let other = words(result.title)
            if other == wanted { return true }
            let (small, large) = other.count < wanted.count ? (other, wanted) : (wanted, other)
            return small.count >= 2 && small.isSubset(of: large)
        }
        return close.count == 1 ? close[0] : nil
    }

    static func year(of result: SearchResult) -> Int? {
        HTML.first("\\b(\\d{4})\\b", in: result.info).flatMap(Int.init)
    }

    /// The words of a name, lowercased, with ё read as е and numbers left out.
    static func words(_ title: String) -> Set<String> {
        Set(title.lowercased().replacingOccurrences(of: "ё", with: "е")
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty && Int($0) == nil })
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

/// A site's "are you a robot?" page instead of the one asked for: a Cloudflare
/// challenge, or AntiBot (kinogo mirrors), which answers 404 with a fake browser
/// error page to clients that do not run JavaScript.
enum BotCheck {
    static func isCheck(_ html: String, status: Int) -> Bool {
        if html.contains("window._cf_chl_opt") { return true }
        guard [403, 404, 429, 503].contains(status) else { return false }
        return html.contains("/antibot/static/")
            || (html.contains("jstcache") && html.contains("ERR_NAME_NOT_RESOLVED"))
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
