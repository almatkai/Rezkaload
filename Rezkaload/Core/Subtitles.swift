import Foundation

struct SubtitleTrack: Codable, Hashable, Sendable {
    let label: String
    let url: URL

    /// ISO code from the file name (`eng.vtt` → `eng`), else the visible label.
    var code: String {
        let stem = url.deletingPathExtension().lastPathComponent.lowercased()
        if (2...3).contains(stem.count), stem.allSatisfy({ $0.isASCII && $0.isLetter }) { return stem }
        return label.safeFilename
    }
}

enum Subtitles {
    /// Player format: `[Русский]/path/rus.vtt,[English]/path/eng.vtt`.
    static func tracks(_ value: String, relativeTo base: URL) -> [SubtitleTrack] {
        HTML.matches("\\[([^\\]]*)\\](.*?)(?=,\\[|$)", in: value).compactMap { match in
            let path = match[2].trimmingCharacters(in: .whitespaces)
            guard !path.isEmpty, let url = try? HTTPClient.webURL(path, relativeTo: base) else { return nil }
            return SubtitleTrack(label: HTML.text(match[1]), url: url)
        }
    }

    /// WebVTT → SubRip: SRT is what TVs, phones and most players pick up beside a video.
    /// `shift` moves cues earlier, for a video that starts later than the source;
    /// cues that end before the new start are dropped.
    static func srt(fromVTT text: String, shift: Double = 0) -> String {
        let normalized = text.replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var cues: [String] = []
        for block in normalized.components(separatedBy: "\n\n") {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            // Header, NOTE, STYLE and REGION blocks never contain a timing line.
            guard let timing = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let parts = lines[timing].components(separatedBy: "-->")
            guard parts.count == 2,
                  let start = seconds(parts[0]),
                  let end = seconds(parts[1].trimmingCharacters(in: .whitespaces).components(separatedBy: " ")[0]),
                  end - shift > 0 else { continue }
            let body = lines[(timing + 1)...].map(cleanTags).filter { !$0.isEmpty }
            guard !body.isEmpty else { continue }
            cues.append("\(cues.count + 1)\n\(timestamp(start - shift)) --> \(timestamp(end - shift))\n" + body.joined(separator: "\n"))
        }
        return cues.joined(separator: "\n\n") + (cues.isEmpty ? "" : "\n")
    }

    /// Milliseconds as seconds, so a shift cannot drift.
    private static func seconds(_ raw: String) -> Double? {
        let value = raw.trimmingCharacters(in: .whitespaces)
        let pieces = value.split(separator: ":").map(String.init)
        guard (2...3).contains(pieces.count) else { return nil }
        let seconds = pieces[pieces.count - 1].split(separator: ".").map(String.init)
        guard let hours = pieces.count == 3 ? Int(pieces[0]) : 0, let minutes = Int(pieces[pieces.count - 2]),
              let whole = Int(seconds[0]) else { return nil }
        let millis = seconds.count > 1 ? Int(seconds[1].padding(toLength: 3, withPad: "0", startingAt: 0).prefix(3)) ?? 0 : 0
        return Double((hours * 3600 + minutes * 60 + whole) * 1000 + millis) / 1000
    }

    private static func timestamp(_ seconds: Double) -> String {
        let millis = max(0, Int((seconds * 1000).rounded()))
        return String(format: "%02d:%02d:%02d,%03d", millis / 3_600_000, millis / 60_000 % 60, millis / 1000 % 60, millis % 1000)
    }

    // SRT understands only basic styling; voice/class/timestamp tags are dropped.
    private static func cleanTags(_ line: String) -> String {
        let stripped = line.replacingOccurrences(of: "<(?!/?(?:i|b|u)>)[^>]*>", with: "", options: .regularExpression)
        return HTML.entities(stripped).trimmingCharacters(in: .whitespaces)
    }
}

/// A plain-text cue on the media file's own timeline.
struct SubtitleCue: Equatable, Sendable {
    let start: Double
    let end: Double
    let text: String
}

/// Prefix maximum end times allow overlapping cues to be queried without
/// scanning the entire subtitle file on every player tick.
struct SubtitleTimeline: Sendable {
    let cues: [SubtitleCue]
    private let maximumEnds: [Double]

    init(_ cues: [SubtitleCue]) {
        self.cues = cues.enumerated().sorted {
            $0.element.start == $1.element.start ? $0.offset < $1.offset : $0.element.start < $1.element.start
        }.map(\.element)
        var maximum = -Double.infinity
        self.maximumEnds = self.cues.map { maximum = max(maximum, $0.end); return maximum }
    }

    func active(at time: Double) -> [SubtitleCue] {
        guard time.isFinite else { return [] }
        var low = 0, high = cues.count
        while low < high {
            let middle = (low + high) / 2
            if cues[middle].start <= time { low = middle + 1 } else { high = middle }
        }
        var index = low
        var result: [SubtitleCue] = []
        while index > 0 {
            index -= 1
            if maximumEnds[index] <= time { break }
            if cues[index].end > time { result.append(cues[index]) }
        }
        return result.reversed()
    }
}

extension Subtitles {
    static func parse(_ text: String) -> [SubtitleCue] {
        let normalized = text.replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var cues: [SubtitleCue] = []
        for block in normalized.components(separatedBy: "\n\n") {
            let lines = block.components(separatedBy: "\n")
            guard let timing = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let parts = lines[timing].components(separatedBy: "-->")
            guard parts.count == 2,
                  let start = seconds(parts[0].replacingOccurrences(of: ",", with: ".")),
                  let endToken = parts[1].split(whereSeparator: { $0.isWhitespace }).first,
                  let end = seconds(String(endToken).replacingOccurrences(of: ",", with: ".")), end > start else { continue }
            let body = lines.dropFirst(timing + 1).joined(separator: "\n")
                .replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
                .replacingOccurrences(of: #"\{\\an[1-9]\}"#, with: "", options: .regularExpression)
            let plain = HTML.entities(body).trimmingCharacters(in: .whitespacesAndNewlines)
            if !plain.isEmpty { cues.append(SubtitleCue(start: start, end: end, text: plain)) }
        }
        return SubtitleTimeline(cues).cues
    }

    static func sidecars(for video: URL, candidates: [URL]) -> [SubtitleTrack] {
        let stem = video.deletingPathExtension().lastPathComponent
        return candidates.compactMap { url in
            guard ["srt", "vtt"].contains(url.pathExtension.lowercased()) else { return nil }
            var name = url.deletingPathExtension().lastPathComponent
            if name.hasPrefix(".") { name.removeFirst() }
            guard name == stem || name.hasPrefix(stem + ".") else { return nil }
            let code = name == stem ? "" : String(name.dropFirst(stem.count + 1))
            let label = code.isEmpty ? "Субтитры" : (Locale(identifier: "ru").localizedString(forLanguageCode: code)?.capitalized ?? code)
            return SubtitleTrack(label: label, url: url)
        }.sorted { $0.url.lastPathComponent < $1.url.lastPathComponent }
    }
}

struct SearchResult: Identifiable, Hashable, Sendable {
    let url: URL
    let title: String
    let posterURL: URL?
    let kind: String
    let info: String
    let episodes: String
    var id: String { url.absoluteString }
}

enum SiteSearch {
    static func url(query: String, site: URL) throws -> URL {
        var components = URLComponents()
        components.scheme = site.scheme
        components.host = site.host
        components.port = site.port
        components.path = "/search/"
        components.queryItems = [URLQueryItem(name: "do", value: "search"), URLQueryItem(name: "subaction", value: "search"),
                                 URLQueryItem(name: "q", value: query)]
        guard let url = components.url else { throw MediaFailure("Некорректный адрес сайта для поиска.") }
        return url
    }

    /// Current `postItem` cards and the classic `b-content__inline_item` layout.
    static func results(html: String, url: URL) -> [SearchResult] {
        var seen = Set<String>()
        let pattern = "<div\\b[^>]*class=[\"'][^\"']*\\b(?:postItem|b-content__inline_item)(?=[\\s\"'])[^>]*>"
        let starts = HTML.matches("(\(pattern))", in: html).map { $0[1] }
        var chunks: [String] = []
        var rest = Substring(html)
        for start in starts {
            guard let range = rest.range(of: start) else { continue }
            if !chunks.isEmpty { chunks[chunks.count - 1] += rest[..<range.lowerBound] }
            chunks.append(start)
            rest = rest[range.upperBound...]
        }
        if !chunks.isEmpty { chunks[chunks.count - 1] += rest }
        return chunks.compactMap { chunk -> SearchResult? in
            let titleLink = HTML.first("(<(?:h2|div)\\b[^>]*class=[\"'][^\"']*\\b(?:postTitle|b-content__inline_item-link)\\b[^>]*>\\s*<a\\b[^>]*>.*?</a>)", in: chunk) ?? ""
            let tag = HTML.first("(<a\\b[^>]*>)", in: titleLink) ?? ""
            let rawLink = HTML.attribute("href", in: tag) ?? HTML.attribute("data-link", in: chunk) ?? HTML.attribute("data-url", in: chunk)
            guard let rawLink, let link = try? HTTPClient.webURL(HTML.entities(rawLink), relativeTo: url),
                  seen.insert(link.absoluteString).inserted else { return nil }
            let title = HTML.first("<a\\b[^>]*>(.*?)</a>", in: titleLink).map(HTML.text) ?? ""
            guard !title.isEmpty else { return nil }
            let image = HTML.first("(<img\\b[^>]*>)", in: chunk) ?? ""
            let poster = [HTML.attribute("data-src", in: image), HTML.attribute("src", in: image)]
                .compactMap { $0 }.first { !$0.hasPrefix("data:") }
                .flatMap { try? HTTPClient.webURL(HTML.entities($0), relativeTo: url) }
            let info = HTML.first("<span\\b[^>]*class=[\"']misc[\"'][^>]*>(.*?)</span>", in: chunk)
                ?? HTML.first("b-content__inline_item-link\\b.*?</a>\\s*<div>(.*?)</div>", in: chunk)
            let episodes = HTML.first("<span\\b[^>]*class=[\"'](?:serialInfo|info)[\"'][^>]*>(.*?)</span>", in: chunk)
            return SearchResult(url: link, title: title, posterURL: poster,
                                kind: HTML.first("<i\\b[^>]*class=[\"']entity[\"'][^>]*>(.*?)</i>", in: chunk).map(HTML.text) ?? "",
                                info: info.map(HTML.text) ?? "", episodes: episodes.map(HTML.text) ?? "")
        }
    }
}
