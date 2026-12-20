import Foundation

/// The public player configuration has unquoted JS keys. Read only the known
/// fields; embedded strings and arrays are decoded as JSON, never executed.
struct CollapsEmbed {
    private static let hosts = ["datavex.ws"]

    static func accepts(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased(), url.path.hasPrefix("/embed/"),
              ["https", "http"].contains(url.scheme?.lowercased() ?? "") else { return false }
        return hosts.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    struct Voice: Codable {
        let hls: URL
        let audio: Int
        let subtitles: [SubtitleTrack]
        let duration: Double?
    }

    private struct Audio: Decodable {
        let names: [String]
        let order: [Int]
    }
    private struct Caption: Decodable { let url: String; let name: String }
    private struct Episode: Decodable {
        let episode: String
        let blocked: Bool?
        let hls: String?
        let audio: Audio?
        let cc: [Caption]?
        let duration: Double?
    }
    private struct Season: Decodable {
        let season: Int
        let blocked: Bool?
        let episodes: [Episode]?
    }

    let title: String
    let blocked: Bool
    let nodes: [CatalogNode]

    init(html: String, url: URL) throws {
        guard html.utf8.count <= 4 * 1024 * 1024,
              let invocation = html.range(of: #"\bmakePlayer\s*\(\s*(?=\{)"#, options: .regularExpression),
              let config = Self.properties(html[invocation.upperBound...]) else {
            throw MediaFailure("Не удалось прочитать конфигурацию плеера Collaps.")
        }
        let heading = Self.decode(String.self, config["title"])
            ?? HTML.first("<title\\b[^>]*>(.*?)</title\\s*>", in: html).map {
                $0.replacingOccurrences(of: #"\s*\(\d+\s+сезон\)\s*-\s*\d+\s+серия\s*$"#, with: "", options: .regularExpression)
            }
        title = heading.map(HTML.text).flatMap { $0.isEmpty ? nil : $0 } ?? "Видео"
        if let field = config["blocked"] {
            guard let flag = Self.decode(Bool.self, field) else {
                throw MediaFailure("Не удалось проверить доступность видео в Collaps.")
            }
            blocked = flag
        } else { blocked = false }
        if blocked { nodes = []; return }

        if let source = config["source"].flatMap(Self.properties) {
            nodes = Self.voices(hls: Self.decode(String.self, source["hls"]),
                                audio: Self.decode(Audio.self, source["audio"]),
                                captions: Self.decode([Caption].self, source["cc"]),
                                duration: Self.decode(Double.self, source["duration"]), relativeTo: url)
        } else if let playlist = config["playlist"].flatMap(Self.properties),
                  let seasons = Self.decode([Season].self, playlist["seasons"]) {
            nodes = seasons.filter { $0.blocked != true }.sorted { $0.season < $1.season }.compactMap { season in
                let episodes = (season.episodes ?? []).compactMap { episode -> (Int, Episode)? in
                    guard episode.blocked != true, let number = Int(episode.episode) else { return nil }
                    return (number, episode)
                }.sorted { $0.0 < $1.0 }.compactMap { number, episode -> CatalogNode? in
                    let voices = Self.voices(hls: episode.hls, audio: episode.audio, captions: episode.cc,
                                            duration: episode.duration, relativeTo: url)
                    guard !voices.isEmpty else { return nil }
                    return CatalogNode(id: "s\(season.season)e\(number)", title: "Серия \(number)", folder: voices, data: nil)
                }
                guard !episodes.isEmpty else { return nil }
                return CatalogNode(id: "s\(season.season)", title: "Сезон \(season.season)", folder: episodes, data: nil)
            }
        } else { nodes = [] }
    }

    private static func voices(hls: String?, audio: Audio?, captions: [Caption]?, duration: Double?,
                               relativeTo url: URL) -> [CatalogNode] {
        guard let hls, !hls.isEmpty, let master = try? HTTPClient.webURL(hls, relativeTo: url), let audio else { return [] }
        let tracks = (captions ?? []).compactMap { caption -> SubtitleTrack? in
            guard !caption.url.isEmpty, let link = try? HTTPClient.webURL(caption.url, relativeTo: url) else { return nil }
            return SubtitleTrack(label: HTML.text(caption.name), url: link)
        }
        let encoder = JSONEncoder()
        var used = Set<String>()
        var renditionIDs = Set<Int>()
        return zip(audio.names, audio.order).compactMap { raw, order in
            let name = HTML.text(raw)
            guard !name.isEmpty, order >= 0, renditionIDs.insert(order).inserted,
                  let data = try? encoder.encode(Voice(hls: master, audio: order, subtitles: tracks,
                                                      duration: duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil })) else { return nil }
            var unique = name
            var suffix = 2
            while !used.insert(unique).inserted { unique = "\(name) (\(suffix))"; suffix += 1 }
            return CatalogNode(id: "audio\(order)", title: unique, data: String(decoding: data, as: UTF8.self))
        }
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ value: Substring?) -> T? {
        value.flatMap { try? JSONDecoder().decode(type, from: Data($0.utf8)) }
    }

    /// Splits the top-level properties of a known object literal, ignoring
    /// separators in nested values and quoted strings. Unknown values are opaque.
    private static func properties(_ value: Substring) -> [String: Substring]? {
        let literal = value.drop(while: { $0.isWhitespace })
        guard literal.first == "{" else { return nil }
        var fields: [String: Substring] = [:]
        var fieldStart = literal.index(after: literal.startIndex)
        var colon: String.Index?
        var stack: [Character] = []
        var quote: Character?
        var escaped = false
        for index in literal[fieldStart...].indices {
            let char = literal[index]
            if let delimiter = quote {
                if escaped { escaped = false }
                else if char == "\\" { escaped = true }
                else if char == delimiter { quote = nil }
                continue
            }
            switch char {
            case "\"", "'", "`": quote = char
            case "{": stack.append("}")
            case "[": stack.append("]")
            case "(": stack.append(")")
            case "}" where stack.isEmpty, "," where stack.isEmpty:
                if let colon {
                    let key = literal[fieldStart..<colon].trimmingCharacters(in: .whitespacesAndNewlines)
                    fields[key] = literal[literal.index(after: colon)..<index]
                }
                if char == "}" { return fields }
                colon = nil
                fieldStart = literal.index(after: index)
            case "}", "]", ")": guard stack.popLast() == char else { return nil }
            case ":" where stack.isEmpty && colon == nil: colon = index
            default: break
            }
        }
        return nil
    }
}
