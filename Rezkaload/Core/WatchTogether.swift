import AVFoundation
import Foundation
import CryptoKit
import Network

/// Durable media identities, with optional disposable stream hints in v3. Never local paths.
enum WatchProtocol {
    static let maximumPayload = 16 * 1024
    static let maximumDescriptor = 14 * 1024
    static let alphabet = Set("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    static func validText(_ value: String, maximum: Int, allowEmpty: Bool = false) -> Bool {
        value.utf16.count <= maximum && !value.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 })
            && (allowEmpty || !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    static func isTailscaleHost(_ input: String) -> Bool {
        let host = input.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        if octets.count == 4, octets.allSatisfy({ part in
            guard !part.isEmpty, part.allSatisfy({ $0.isASCII && $0.isNumber }), let byte = UInt8(part) else { return false }
            return String(byte) == String(part) // No octal/leading-zero aliases.
        }) {
            return octets[0] == "100" && (64...127).contains(Int(octets[1])!)
        }
        if let address = IPv6Address(host) {
            return Array(address.rawValue.prefix(6)) == [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0]
        }
        return host.hasSuffix(".ts.net") && host.count > 7
            && host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
                !label.isEmpty && label.first != "-" && label.last != "-" && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
            }
    }

    static func allowsPlaintext(_ host: String) -> Bool {
        ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host.lowercased()) || isTailscaleHost(host)
    }

    static func endpoint(_ text: String) throws -> URL {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty, !input.contains(where: { $0.isWhitespace }), !input.contains("\\"),
              var parts = URLComponents(string: input.contains("://") ? input : "wss://" + input) else { throw WatchFailure("Некорректный адрес сервера.") }
        if !input.contains("://"), let host = parts.host { parts.scheme = allowsPlaintext(host) ? "ws" : "wss" }
        if parts.path.isEmpty { parts.path = "/ws" }
        guard let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path == "/ws", parts.port.map({ (1...65535).contains($0) }) ?? true,
              parts.scheme == "wss" || (parts.scheme == "ws" && allowsPlaintext(host)),
              let url = parts.url else { throw WatchFailure("Укажите WSS-адрес сервера. WS разрешён только для Tailscale и loopback.") }
        return url
    }

    static func parseInvite(_ text: String) throws -> (endpoint: URL, code: String?) {
        let fields = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard (1...2).contains(fields.count) else { throw WatchFailure("Некорректное приглашение.") }
        let url = try endpoint(fields[0])
        // A scheme-less invitation must not silently turn a LAN address into WSS.
        // Explicit WSS remains available for separately configured external servers.
        if fields.count == 2, !fields[0].contains("://"), let host = url.host,
           IPv4Address(host) != nil, !allowsPlaintext(host) { throw WatchFailure("Для прямого подключения используйте адрес Tailscale.") }
        return (url, try fields.count == 2 ? roomCode(fields[1]) : nil)
    }

    static func roomCode(_ value: String) throws -> String {
        let code = value.replacingOccurrences(of: "-", with: "").uppercased()
        guard value.range(of: "^(?:[0-9A-HJKMNP-TV-Z]{12}|[0-9A-HJKMNP-TV-Z]{4}-[0-9A-HJKMNP-TV-Z]{4}-[0-9A-HJKMNP-TV-Z]{4})$", options: [.regularExpression, .caseInsensitive]) != nil,
              code.count == 12, code.allSatisfy({ alphabet.contains($0) }) else {
            throw WatchFailure("Код комнаты должен содержать 12 символов.")
        }
        return code
    }

    static func pageURL(_ url: URL) throws -> URL {
        guard url.absoluteString.utf16.count <= 2048, !url.absoluteString.contains("\\"),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              ["http", "https"].contains(parts.scheme?.lowercased() ?? ""),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              !parts.path.lowercased().contains(".m3u8"),
              !["mp4", "webm", "mkv", "mpd"].contains(url.pathExtension.lowercased()),
              !parts.path.lowercased().split(separator: "/").contains("embed") else {
            throw WatchFailure("Откройте карточку фильма либо одинаковые локальные файлы. Прямая ссылка на поток не передаётся.")
        }
        parts.query = nil; parts.fragment = nil
        guard let safe = parts.url else { throw WatchFailure("Некорректная карточка видео.") }
        return safe
    }

    static func validStreamURL(_ raw: String, maximum: Int = 4096) -> Bool {
        guard raw.utf16.count <= maximum, !raw.contains(where: \.isWhitespace), !raw.contains("\\"),
              let parts = URLComponents(string: raw),
              ["http", "https"].contains(parts.scheme?.lowercased() ?? ""),
              parts.host?.isEmpty == false, parts.user == nil, parts.password == nil,
              parts.fragment == nil, parts.url != nil else { return false }
        return true
    }

    /// Three samples are always hashed, even when the ranges overlap.
    static func fingerprint(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        let count = min(UInt64(1_048_576), size)
        var hash = SHA256()
        hash.update(data: Data("rezkaload-local-v1:\(size):".utf8))
        for offset in [UInt64(0), (size > 1_048_576 ? size - 1_048_576 : 0) / 2, size - count] {
            try handle.seek(toOffset: offset)
            let bytes = try handle.read(upToCount: Int(count)) ?? Data()
            guard bytes.count == Int(count) else { throw WatchFailure("Файл изменился во время проверки.") }
            hash.update(data: bytes)
        }
        guard try handle.seekToEnd() == size else { throw WatchFailure("Файл изменился во время проверки.") }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

struct WatchFailure: LocalizedError { let message: String; init(_ message: String) { self.message = message }; var errorDescription: String? { message } }

struct WatchMedia: Codable, Equatable, Sendable {
    let kind: String
    let title: String
    var pageURL: URL?
    var year: String?
    var folderTitles: [String]?
    var voiceTitle: String?
    var qualityHeight: Int?
    var duration: Double?
    var fingerprint: String?
    var stream: WatchStreamHint?

    var downloadSpec: DownloadSpec? {
        guard kind == "catalog", let pageURL else { return nil }
        return DownloadSpec(pageURL: pageURL, title: title, year: year ?? "", folderTitles: folderTitles ?? [],
                            voiceTitle: voiceTitle, qualityHeight: qualityHeight ?? 0)
    }

    enum CodingKeys: String, CodingKey {
        case kind, title, pageURL, year, folderTitles, voiceTitle, qualityHeight, duration, fingerprint, stream
    }

    init(kind: String, title: String, pageURL: URL? = nil, year: String? = nil, folderTitles: [String]? = nil,
         voiceTitle: String? = nil, qualityHeight: Int? = nil, duration: Double? = nil,
         fingerprint: String? = nil, stream: WatchStreamHint? = nil) {
        self.kind = kind; self.title = title; self.pageURL = pageURL; self.year = year
        self.folderTitles = folderTitles; self.voiceTitle = voiceTitle; self.qualityHeight = qualityHeight
        self.duration = duration; self.fingerprint = fingerprint; self.stream = stream
    }

    init(from decoder: Decoder) throws {
        let keys = try decoder.container(keyedBy: WatchWireKey.self)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decode(String.self, forKey: .kind)
        let allowed = kind == "local" ? ["kind", "title", "duration", "fingerprint"]
            : ["kind", "title", "pageURL", "year", "folderTitles", "voiceTitle", "qualityHeight", "stream"]
        guard Set(keys.allKeys.map(\.stringValue)).isSubset(of: Set(allowed)) else { throw WatchFailure("Некорректное описание видео.") }
        title = try c.decode(String.self, forKey: .title)
        if let raw = try c.decodeIfPresent(String.self, forKey: .pageURL) {
            guard !raw.contains(where: \.isWhitespace), !raw.contains("\\"), raw.removingPercentEncoding != nil,
                  let url = URL(string: raw) else { throw WatchFailure("Некорректная карточка видео.") }
            pageURL = url
        }
        if c.contains(.year), let number = try? c.decode(Int.self, forKey: .year), (0...9999).contains(number) { year = String(number) }
        else { year = try c.decodeIfPresent(String.self, forKey: .year) }
        folderTitles = try c.decodeIfPresent([String].self, forKey: .folderTitles)
        voiceTitle = try c.decodeIfPresent(String.self, forKey: .voiceTitle)
        qualityHeight = try c.decodeIfPresent(Int.self, forKey: .qualityHeight)
        duration = try c.decodeIfPresent(Double.self, forKey: .duration)
        fingerprint = try c.decodeIfPresent(String.self, forKey: .fingerprint)
        stream = c.contains(.stream) ? try c.decode(WatchStreamHint.self, forKey: .stream) : nil
    }

    /// Keep the identity even when subtitles or a CDN hint would exceed the wire budget.
    func fittingWireBudget() throws -> WatchMedia {
        var result = self
        if try result.encoded().count > WatchProtocol.maximumDescriptor { result.stream?.subtitles = nil }
        if try result.encoded().count > WatchProtocol.maximumDescriptor { result.stream = nil }
        try result.validate()
        return result
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    func validate() throws {
        guard WatchProtocol.validText(title, maximum: 300) else { throw WatchFailure("Некорректное название видео.") }
        if kind == "catalog" {
            guard let pageURL, try WatchProtocol.pageURL(pageURL) == pageURL,
                  let folderTitles, folderTitles.count <= 16, folderTitles.allSatisfy({ WatchProtocol.validText($0, maximum: 160) }),
                  let qualityHeight, (0...8640).contains(qualityHeight),
                  WatchProtocol.validText(year ?? "", maximum: 100, allowEmpty: true),
                  WatchProtocol.validText(voiceTitle ?? "", maximum: 160, allowEmpty: true),
                  duration == nil, fingerprint == nil else { throw WatchFailure("Некорректная карточка видео.") }
        } else if kind == "local" {
            guard let duration, duration.isFinite, duration > 0, duration <= 604_800,
                  let fingerprint, fingerprint.count == 64,
                  fingerprint.allSatisfy({ "0123456789abcdef".contains($0) }),
                  pageURL == nil, year == nil, folderTitles == nil, voiceTitle == nil, qualityHeight == nil, stream == nil else {
                throw WatchFailure("Некорректное описание локального видео.")
            }
        } else { throw WatchFailure("Неизвестный тип видео.") }
        try stream?.validate()
        guard try encoded().count <= WatchProtocol.maximumDescriptor else { throw WatchFailure("Описание видео слишком большое.") }
    }
}

extension DownloadSpec {
    func matchesWatchIdentity(_ other: DownloadSpec, includingQuality: Bool = true) -> Bool {
        (try? WatchProtocol.pageURL(pageURL)) == (try? WatchProtocol.pageURL(other.pageURL))
            && folderTitles == other.folderTitles && (voiceTitle ?? "") == (other.voiceTitle ?? "")
            && (!includingQuality || qualityHeight == other.qualityHeight)
    }
}

enum WatchHistory {
    /// Pure history mutation: receiving an offer must not resolve the card or move its bookmark.
    static func record(_ media: WatchMedia, in items: inout [DownloadItem], directory: URL?,
                       format: OutputFormat = .mp4, subtitles: Bool = true, seriesFolders: Bool = true) -> DownloadItem? {
        guard let spec = media.downloadSpec else { return nil }
        if let index = items.firstIndex(where: { $0.spec.map { spec.matchesWatchIdentity($0) } ?? false }) {
            if let hint = media.stream {
                items[index].streamURL = URL(string: hint.url)
                items[index].streamReferer = hint.referer.flatMap(URL.init(string:))
                items[index].streamAudioURL = nil
            }
            return items[index]
        }
        var configured = spec
        configured.format = format; configured.subtitles = subtitles; configured.seriesFolders = seriesFolders
        var item = DownloadItem(streamSpec: configured, streamURL: media.stream.flatMap { URL(string: $0.url) },
                                referer: media.stream?.referer.flatMap(URL.init(string:)), directoryURL: directory)
        item.playbackDuration = media.stream?.duration
        items.insert(item, at: 0)
        return item
    }
}

private struct WatchWireKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

struct WatchStreamHint: Codable, Equatable, Sendable {
    struct Subtitle: Codable, Equatable, Sendable {
        let label: String
        let url: String
        init(label: String, url: String) { self.label = label; self.url = url }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: WatchWireKey.self)
            guard Set(c.allKeys.map(\.stringValue)) == ["label", "url"] else { throw WatchFailure("Некорректные субтитры.") }
            label = try c.decode(String.self, forKey: WatchWireKey(stringValue: "label")!)
            url = try c.decode(String.self, forKey: WatchWireKey(stringValue: "url")!)
        }
    }
    let url: String
    var referer: String?
    var duration: Double?
    var subtitles: [Subtitle]?

    init(url: String, referer: String? = nil, duration: Double? = nil, subtitles: [Subtitle]? = nil) {
        self.url = url; self.referer = referer; self.duration = duration; self.subtitles = subtitles
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: WatchWireKey.self)
        guard Set(c.allKeys.map(\.stringValue)).isSubset(of: ["url", "referer", "duration", "subtitles"]) else { throw WatchFailure("Некорректная подсказка потока.") }
        func key(_ name: String) -> WatchWireKey { WatchWireKey(stringValue: name)! }
        url = try c.decode(String.self, forKey: key("url"))
        referer = c.contains(key("referer")) ? try c.decode(String.self, forKey: key("referer")) : nil
        duration = c.contains(key("duration")) ? try c.decode(Double.self, forKey: key("duration")) : nil
        subtitles = c.contains(key("subtitles")) ? try c.decode([Subtitle].self, forKey: key("subtitles")) : nil
    }
    func validate() throws {
        guard WatchProtocol.validStreamURL(url), referer.map({ WatchProtocol.validStreamURL($0, maximum: 2048) }) ?? true,
              duration.map({ $0.isFinite && $0 > 0 && $0 <= 604800 }) ?? true,
              subtitles.map({ $0.count <= 8 && $0.allSatisfy { WatchProtocol.validText($0.label, maximum: 160) && WatchProtocol.validStreamURL($0.url) } }) ?? true else {
            throw WatchFailure("Некорректная подсказка потока.")
        }
    }
}

/// A disposable hint gets one bounded GET, never an automatic retry. Reading only the
/// signature also bounds memory if a server ignores Range or returns a large playlist.
enum WatchHintProbe {
    static func isPlaylist(_ url: URL) -> Bool { ["m3u", "m3u8"].contains(url.pathExtension.lowercased()) }
    static func hasPlaylistSignature(_ prefix: Data) -> Bool {
        var text = String(decoding: prefix, as: UTF8.self)
        if text.first == "\u{feff}" { text.removeFirst() }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U")
    }
    private final class Redirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        var count = 0
        let referer: String?
        init(referer: String?) { self.referer = referer }
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            count += 1
            guard count <= 5, let url = request.url, WatchProtocol.validStreamURL(url.absoluteString) else { completionHandler(nil); return }
            var request = request
            request.setValue(referer, forHTTPHeaderField: "Referer")
            completionHandler(request)
        }
    }
    static func check(_ hint: WatchStreamHint, configuration: URLSessionConfiguration = .ephemeral, timeout: TimeInterval = 5) async -> Bool {
        guard (try? hint.validate()) != nil, let url = URL(string: hint.url) else { return false }
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue(hint.referer, forHTTPHeaderField: "Referer")
        let playlist = isPlaylist(url)
        if !playlist { request.setValue("bytes=0-0", forHTTPHeaderField: "Range") }
        do {
            let (bytes, response) = try await session.bytes(for: request, delegate: Redirects(referer: hint.referer))
            guard let response = response as? HTTPURLResponse else { return false }
            if !playlist { return [200, 206].contains(response.statusCode) && !Task.isCancelled }
            guard response.statusCode == 200 else { return false }
            var prefix = Data()
            for try await byte in bytes {
                try Task.checkCancellation()
                prefix.append(byte)
                if hasPlaylistSignature(prefix) { return true }
                if prefix.count >= 4096 { return false }
            }
        } catch { return false }
        return false
    }
}

/// Pure readiness latch shared in semantics with the Windows client. `now` is
/// monotonic milliseconds; media positions and buffered ranges are seconds.
struct WatchReadiness {
    /// About one HLS chunk buffered ahead, or a short run of stable playability.
    static let ahead = 6.0, fallbackMS = 4_000.0
    private(set) var ready = false
    private(set) var playableSince: Double?
    private var latched = false

    static func fastNetwork(segmentsDuration: Double, transferDuration: Double) -> Bool {
        segmentsDuration.isFinite && transferDuration.isFinite && segmentsDuration >= 4
            && transferDuration > 0 && segmentsDuration / transferDuration >= 3
    }

    /// A short playability dip keeps the latch; only an explicit reset (a new value on
    /// stall/seek/barrier) re-arms the buffered-ahead threshold.
    mutating func update(playable: Bool, position: Double, duration: Double,
                         ranges: [ClosedRange<Double>], now: Double, fast: Bool = false) -> Bool {
        latched = latched || ready
        guard playable else { ready = false; playableSince = nil; return false }
        if latched { ready = true; return true }
        if playableSince == nil { playableSince = now }
        var end = position
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if range.lowerBound <= end + 0.05, range.upperBound >= position { end = max(end, range.upperBound) }
        }
        let enough = end - position >= (fast ? 3 : Self.ahead) || (duration > 0 && end >= duration - 0.25)
        ready = ready || enough || now - playableSince! >= Self.fallbackMS
        return ready
    }
}

struct WatchTimeline: Codable, Equatable, Sendable {
    let revision: Int
    let paused: Bool
    let position: Double
    let rate: Double
    let at: Double
    let reason: String

    func position(at serverTime: Double) -> Double {
        position + (paused ? 0 : max(0, serverTime - at) / 1000 * rate)
    }

    var isValid: Bool { revision >= 0 && position.isFinite && position >= 0 && rate.isFinite && (0.5...2).contains(rate) && at.isFinite }

    enum Correction: Equatable { case none, seek(Double), rate(Double) }
    /// Shared sync controller, identical to `drift()` in windows/src/core/watch-protocol.js.
    /// Dead-band 20 ms (10 ms once correcting); rate proportional to the error (1 % per 10 ms,
    /// at most ±6 %, pitch-preserving); seek only for > 1 s while playing or > 0.12 s paused.
    func correction(localPosition: Double, serverTime: Double, correcting: Bool = false) -> Correction {
        let target = position(at: serverTime)
        let drift = target - localPosition
        if abs(drift) > (paused ? 0.12 : 1) { return .seek(target) }
        if paused || abs(drift) < (correcting ? 0.01 : 0.02) { return .none }
        // floor(x + 0.5) matches JavaScript Math.round, including negative halves.
        let adjust = (min(0.06, max(-0.06, drift)) * 1000 + 0.5).rounded(.down) / 1000
        return .rate(rate * (1 + adjust))
    }
}

struct WatchPeer: Codable, Equatable, Sendable {
    let id: String
    let name: String
    let isHost: Bool
    let connected: Bool
    let ready: Bool
    let buffering: Bool
    var duration: Double?
    /// Joining, rejoining or stepped away: the room does not wait for this viewer.
    var catchingUp: Bool?
    /// The video is open on this device. Hosts before 2.9.2 do not say.
    var viewing: Bool?
    /// Connected and, as far as the room knows, still has the video open.
    var watching: Bool { connected && viewing != false }
}

/// Tells the room whether the video is open here, once per change. The room drops the video
/// when the last viewer closes it, so this must reflect the window, not the loading state.
struct WatchViewingReport {
    private var sent: Bool?
    mutating func reset() { sent = nil }
    /// `known` is what the last snapshot said about this device; nil means an older host
    /// that would reject the message. Returns the value to send, if any.
    mutating func next(viewing: Bool, known: Bool?) -> Bool? {
        guard let known else { return nil }
        guard viewing != (sent ?? known) else { return nil }
        sent = viewing
        return viewing
    }
}

/// Lowest-RTT sample from a bounded window avoids queueing-delay bias.
struct WatchClock {
    private var samples: [(rtt: Double, offset: Double)] = []
    var offset: Double { samples.min(by: { $0.rtt < $1.rtt })?.offset ?? 0 }
    var hasSample: Bool { !samples.isEmpty }
    mutating func record(sent: Double, received: Double, server: Double) {
        guard sent.isFinite, received.isFinite, server.isFinite, received >= sent, received - sent < 10_000 else { return }
        samples.append((received - sent, server - (sent + received) / 2))
        if samples.count > 16 { samples.removeFirst() }
    }
    func serverTime(local: Double) -> Double { local + offset }
}

struct WatchMessage: Decodable {
    let v: Int
    let type: String
    var code: String?
    var message: String?
    var reason: String?
    var participantId: String?
    var resumeToken: String?
    var isHost: Bool?
    var serverTime: Double?
    var t0: Double?
    var epoch: Int?
    var barrier: Int?
    var media: WatchMedia?
    var mediaBy: String?
    var state: WatchTimeline?
    var peers: [WatchPeer]?
    var lastControl: WatchControlAck?
}

/// The last control the room accepted; its sender skips intermediate states until it sees it.
struct WatchControlAck: Decodable, Equatable {
    let by: String
    let action: String
    let revision: Int
}

/// AVKit and keyboard transport share this interception point. With no handler the
/// superclass retains all solo playback semantics. Remote writes never re-enter it.
final class RoomAwarePlayer: AVPlayer {
    var roomControl: ((String, Double?) -> Void)? { didSet { configureFallback() } }
    private var jumpObserver: NSObjectProtocol?
    private var stallObserver: NSObjectProtocol?
    private var statusObserver: NSKeyValueObservation?
    /// Set when AVFoundation reports a playback stall; cleared by the next remote start/rate/seek.
    /// With automaticallyWaitsToMinimizeStalling off, a stall drops `rate` to 0 — that is not a user pause.
    private(set) var stalledAt: TimeInterval?
    private var remoteSeeking = false
    /// Uptime of the last start/seek/rate the room applied. AVFoundation posts time jumps around
    /// those itself, so a jump right after one is never mistaken for the viewer's own seek.
    private var lastRemoteAt = 0.0
    private var expectedRate: Float = 0
    private var referencePosition = 0.0
    private var referenceUptime = ProcessInfo.processInfo.systemUptime
    private var expectedPosition: Double {
        referencePosition + max(0, ProcessInfo.processInfo.systemUptime - referenceUptime) * Double(expectedRate)
    }
    private func anchor(_ position: Double? = nil) {
        referencePosition = position ?? currentTime().seconds
        referenceUptime = ProcessInfo.processInfo.systemUptime
    }
    /// Re-anchor on the observed playhead while room playback runs normally, so a slow start or
    /// a short freeze never accumulates into a phantom "jump".
    func reanchor() { guard !remoteSeeking, !applyingSuper else { return }; anchor() }
    private func markRemote() { lastRemoteAt = ProcessInfo.processInfo.systemUptime }
    private func configureFallback() {
        if let jumpObserver { NotificationCenter.default.removeObserver(jumpObserver) }
        if let stallObserver { NotificationCenter.default.removeObserver(stallObserver) }
        statusObserver = nil; jumpObserver = nil; stallObserver = nil; stalledAt = nil
        guard roomControl != nil else { return }
        anchor(); expectedRate = super.rate
        stallObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemPlaybackStalled, object: nil, queue: .main) { [weak self] note in
            guard let self, let item = note.object as? AVPlayerItem, item === self.currentItem else { return }
            self.stalledAt = ProcessInfo.processInfo.systemUptime
            self.interception?("stalled")
        }
        jumpObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemTimeJumped, object: nil, queue: .main) { [weak self] note in
            guard let self, let item = note.object as? AVPlayerItem, item === self.currentItem,
                  !self.applyingSuper, !self.remoteSeeking, self.roomControl != nil else { return }
            let position = self.currentTime().seconds
            // Only a real skip is the viewer's: at least a second away from where playback should be,
            // not right after a room operation, not during a stall. Small jumps are AVFoundation's
            // own (rate/time-base changes, seek completion) and must never become a room seek.
            guard position.isFinite, abs(position - self.expectedPosition) > 1,
                  ProcessInfo.processInfo.systemUptime - self.lastRemoteAt > 1.5, self.stalledAt == nil else { self.anchor(); return }
            let authoritative = self.expectedPosition
            self.interception?("fallback.timeJumped")
            _ = self.scrub(to: CMTime(seconds: position, preferredTimescale: 600))
            self.remoteSeek(to: CMTime(seconds: max(0, authoritative), preferredTimescale: 600)) { _ in }
        }
        statusObserver = observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            guard let self, !self.applyingSuper, !self.remoteSeeking, self.roomControl != nil else { return }
            let actual = self.rate
            guard abs(actual - self.expectedRate) > 0.001 else { return }
            // A stall (empty buffer) stops playback by itself; only the room controller reacts to it.
            if actual == 0, self.stalledAt != nil || self.currentItem?.isPlaybackBufferEmpty == true { return }
            self.interception?("fallback.timeControlStatus")
            self.roomControl?(actual == 0 ? "pause" : "play", nil)
        }
    }
    deinit {
        scrub?.cancel(); scrubCompletion?(false)
        if let jumpObserver { NotificationCenter.default.removeObserver(jumpObserver) }
        if let stallObserver { NotificationCenter.default.removeObserver(stallObserver) }
    }
    var interception: ((String) -> Void)?
    private var applyingSuper = false
    private var scrub: DispatchWorkItem?
    private var scrubCompletion: ((Bool) -> Void)?
    private(set) var remoteGeneration = UUID()
    private(set) var remoteRevision = -1

    func tagRemote(generation: UUID, revision: Int) {
        if remoteGeneration != generation {
            remoteGeneration = generation
            cancelScrub(); remoteSeeking = false
        }
        if remoteRevision != revision { remoteSeeking = false }
        remoteRevision = revision
    }
    func remotePause() { anchor(); expectedRate = 0; applyingSuper = true; defer { applyingSuper = false }; super.pause() }
    func remoteRate(_ value: Float) {
        anchor(); expectedRate = value; stalledAt = nil; markRemote()
        applyingSuper = true; defer { applyingSuper = false }; super.rate = value
    }
    /// Frame-accurate shared start: playback begins at `hostTime` on the host clock. Needs
    /// automaticallyWaitsToMinimizeStalling == false (AVFoundation raises otherwise), so the
    /// caller falls back to `remoteRate` when waiting is enabled.
    /// With `itemTime`, that exact frame is shown at `hostTime` (no drift from where the paused
    /// player happened to stop).
    @discardableResult func remoteStart(rate value: Float, itemTime: Double? = nil, atHostTime hostTime: CMTime) -> Bool {
        guard !automaticallyWaitsToMinimizeStalling, currentItem?.status == .readyToPlay, hostTime.isValid else { return false }
        let delay = max(0, CMTimeSubtract(hostTime, CMClockGetTime(CMClockGetHostTimeClock())).seconds)
        referencePosition = itemTime ?? currentTime().seconds
        referenceUptime = ProcessInfo.processInfo.systemUptime + (delay.isFinite ? delay : 0)
        expectedRate = value; stalledAt = nil; lastRemoteAt = ProcessInfo.processInfo.systemUptime + (delay.isFinite ? delay : 0)
        applyingSuper = true; defer { applyingSuper = false }
        let time = itemTime.map { CMTime(seconds: max(0, $0), preferredTimescale: 600_000) } ?? .invalid
        super.setRate(value, time: time, atHostTime: hostTime)
        return true
    }
    /// Decode ahead so a scheduled start shows frames at once instead of stuttering behind the room.
    func remotePreroll(rate value: Float, completion: @escaping (Bool) -> Void) {
        guard status == .readyToPlay, currentItem?.status == .readyToPlay, super.rate == 0 else { completion(false); return }
        super.preroll(atRate: value, completionHandler: completion)
    }
    func remoteSeek(to time: CMTime, completion: @escaping (Bool) -> Void) {
        applyingSuper = true; remoteSeeking = true; anchor(time.seconds); stalledAt = nil; markRemote()
        defer { applyingSuper = false }
        let generation = remoteGeneration, revision = remoteRevision
        super.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] success in
            if let self, self.remoteGeneration == generation, self.remoteRevision == revision {
                self.anchor(); self.remoteSeeking = false; self.markRemote()
            }
            completion(success)
        }
    }
    private func route(_ action: String, _ value: Double? = nil) -> Bool {
        guard !applyingSuper else { return false }
        interception?(action)
        guard let roomControl else { return false }
        roomControl(action, value); return true
    }
    override func play() { if !route("play") { super.play() } }
    override func pause() { if !route("pause") { super.pause() } }
    override func playImmediately(atRate rate: Float) {
        if !applyingSuper, roomControl != nil { _ = route("playAtRate", Double(rate)) }
        else { super.playImmediately(atRate: rate) }
    }
    override var rate: Float {
        get { super.rate }
        set {
            guard !applyingSuper, roomControl != nil else { super.rate = newValue; return }
            if newValue < 0 { _ = scrub(to: CMTime(seconds: max(0, currentTime().seconds - 10), preferredTimescale: 600)) }
            else if newValue == 0 { _ = route("pause") }
            else if super.rate == 0 { _ = route(newValue == super.defaultRate ? "play" : "playAtRate", Double(newValue)) }
            else { _ = route("rate", Double(newValue)) }
        }
    }
    override var defaultRate: Float {
        get { super.defaultRate }
        set { if !route("rate", Double(newValue)) { super.defaultRate = newValue } }
    }
    private func cancelScrub() {
        scrub?.cancel(); scrub = nil
        let completion = scrubCompletion; scrubCompletion = nil
        completion?(false)
    }
    private func scrub(to time: CMTime, completion: ((Bool) -> Void)? = nil) -> Bool {
        guard !applyingSuper, roomControl != nil else { return false }
        interception?("seek")
        cancelScrub()
        let generation = remoteGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.remoteGeneration == generation else { return }
            self.scrub = nil
            let completion = self.scrubCompletion; self.scrubCompletion = nil
            self.roomControl?("seek", time.seconds); completion?(false)
        }
        scrub = work; scrubCompletion = completion
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(250), execute: work)
        return true
    }
    override func seek(to time: CMTime) { if !scrub(to: time) { super.seek(to: time) } }
    override func seek(to time: CMTime, completionHandler: @escaping (Bool) -> Void) {
        if !scrub(to: time, completion: completionHandler) { super.seek(to: time, completionHandler: completionHandler) }
    }
    override func seek(to time: CMTime, toleranceBefore: CMTime, toleranceAfter: CMTime) {
        if !scrub(to: time) { super.seek(to: time, toleranceBefore: toleranceBefore, toleranceAfter: toleranceAfter) }
    }
    override func seek(to time: CMTime, toleranceBefore: CMTime, toleranceAfter: CMTime, completionHandler: @escaping (Bool) -> Void) {
        if !scrub(to: time, completion: completionHandler) { super.seek(to: time, toleranceBefore: toleranceBefore, toleranceAfter: toleranceAfter, completionHandler: completionHandler) }
    }
    override func seek(to date: Date) {
        guard roomControl != nil else { super.seek(to: date); return }
        guard let current = currentItem?.currentDate() else { return }
        _ = scrub(to: CMTime(seconds: currentTime().seconds + date.timeIntervalSince(current), preferredTimescale: 600))
    }
    override func seek(to date: Date, completionHandler: @escaping (Bool) -> Void) {
        guard roomControl != nil else { super.seek(to: date, completionHandler: completionHandler); return }
        seek(to: date); completionHandler(false)
    }
}

/// Append-only JSON-lines diagnostics for watch-together (~/Library/Logs/Rezkaload/watch.log),
/// one line per room-affecting decision. Scalars only; never URLs, tokens or file paths.
final class WatchLog: @unchecked Sendable {
    static let shared = WatchLog()
    let file: URL
    private let queue = DispatchQueue(label: "rezkaload.watch-log", qos: .utility)
    private let maxBytes: Int
    private var window = 0, count = 0
    init(directory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Rezkaload"), maxBytes: Int = 5 * 1024 * 1024) {
        file = directory.appendingPathComponent("watch.log"); self.maxBytes = maxBytes
    }
    func write(_ event: String, _ fields: [String: Any] = [:]) {
        let time = Date()
        let second = Int(time.timeIntervalSince1970)
        queue.async { [self] in
            if second != window { window = second; count = 0 }
            count += 1
            guard count <= 40 else { return }
            var line: [String: Any] = ["t": ISO8601DateFormatter.watchLog.string(from: time), "src": "mac", "event": event]
            for (key, value) in fields.prefix(20) {
                switch value {
                case let number as Double where number.isFinite: line[key] = (number * 1000).rounded() / 1000
                case let number as Int: line[key] = number
                case let flag as Bool: line[key] = flag
                case let text as String where text.count <= 64 && !text.contains("/") && !text.contains(":"): line[key] = text
                default: continue
                }
            }
            guard var data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]) else { return }
            data.append(0x0A)
            let manager = FileManager.default
            try? manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let size = (try? manager.attributesOfItem(atPath: file.path)[.size]) as? Int, size + data.count > maxBytes {
                let old = file.deletingLastPathComponent().appendingPathComponent("watch.1.log")
                try? manager.removeItem(at: old); try? manager.moveItem(at: file, to: old)
            }
            if let handle = try? FileHandle(forWritingTo: file) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd(); try? handle.write(contentsOf: data)
            } else { try? data.write(to: file) }
        }
    }
    /// Test hook: wait until queued lines are on disk.
    func flush() { queue.sync {} }
}

/// sync.log next to watch.log: one readable line every 5 s of shared playback. Samples sit on the
/// room clock's 5-second grid, so a Mac line and a Windows line with the same «комната» time are
/// the same moment and their «отставание» values can be subtracted (scripts/watch-sync-compare.mjs).
final class WatchSyncLog: @unchecked Sendable {
    static let shared = WatchSyncLog()
    let file: URL
    private let queue = DispatchQueue(label: "rezkaload.sync-log", qos: .utility)
    private let maxBytes: Int
    private var title: String?
    init(directory: URL = WatchLog.shared.file.deletingLastPathComponent(), maxBytes: Int = 5 * 1024 * 1024) {
        file = directory.appendingPathComponent("sync.log"); self.maxBytes = maxBytes
    }
    /// `errorMs` is how far this device is behind the room timeline (+ behind, − ahead).
    func sample(roomMs: Double, position: Double, errorMs: Double, rate: Double, ahead: Double, title: String) {
        let text = "комната \(Self.roomTime(roomMs))  фильм \(Self.clock(position))  отставание \(Self.signed(errorMs)) мс  "
            + "скорость \(String(format: "%.3f", rate))  буфер \(String(format: "%.1f", ahead)) с"
        append(text, header: title)
    }
    func note(_ text: String) { append(text, header: nil) }
    private func append(_ text: String, header: String?) {
        let time = Date()
        queue.async { [self] in
            var lines = ""
            if let header, header != title {
                title = header
                let name = header.split(whereSeparator: \.isNewline).joined(separator: " ").prefix(120)
                lines += "\(Self.stamp(time))  ▶ Mac: совместный просмотр\(name.isEmpty ? "" : " «\(name)»"). «отставание» — насколько это устройство позади общей шкалы комнаты (+ отстаёт, − спешит)\n"
            }
            lines += "\(Self.stamp(time))  \(text)\n"
            let data = Data(lines.utf8), manager = FileManager.default
            try? manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let size = (try? manager.attributesOfItem(atPath: file.path)[.size]) as? Int, size + data.count > maxBytes {
                let old = file.deletingLastPathComponent().appendingPathComponent("sync.1.log")
                try? manager.removeItem(at: old); try? manager.moveItem(at: file, to: old)
            }
            if let handle = try? FileHandle(forWritingTo: file) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd(); try? handle.write(contentsOf: data)
            } else { try? data.write(to: file) }
        }
    }
    /// Test hook: wait until queued lines are on disk.
    func flush() { queue.sync {} }

    private static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter.string(from: date)
    }
    /// Room clock in UTC, the same on both devices whatever their time zones.
    static func roomTime(_ ms: Double) -> String {
        let seconds = Int((ms / 1000).rounded(.down)) % 86_400
        return String(format: "%02d:%02d:%02dZ", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }
    static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "—" }
        let total = max(0, seconds), whole = Int(total)
        return String(format: "%02d:%02d:%06.3f", whole / 3600, whole / 60 % 60, total - Double(whole / 60 * 60))
    }
    static func signed(_ ms: Double) -> String { "\(ms >= 0 ? "+" : "−")\(Int(abs(ms).rounded()))" }
}

extension ISO8601DateFormatter {
    static let watchLog: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return formatter
    }()
}

/// One preparation per media key. Cancellation revokes late completions as well as the task.
@MainActor
final class WatchPreparation<Key: Equatable, Value> {
    private var key: Key?
    private var task: Task<Value, Error>?
    private var expiresAt = Double.infinity
    private var generation = UUID()
    private let now: () -> Double
    init(now: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }) { self.now = now }
    func prepare(key: Key, operation: @escaping @MainActor () async throws -> Value) -> Task<Value, Error> {
        if self.key == key, let task, now() < expiresAt { return task }
        cancel()
        self.key = key
        let id = generation
        let task = Task { @MainActor [weak self] in
            do {
                let value = try await operation()
                try Task.checkCancellation()
                guard let self, self.generation == id else { throw CancellationError() }
                self.expiresAt = self.now() + 600
                return value
            } catch {
                if self?.generation == id { self?.task = nil; self?.key = nil }
                throw error
            }
        }
        self.task = task
        return task
    }
    func cancel() {
        generation = UUID(); task?.cancel(); task = nil; key = nil; expiresAt = .infinity
    }
}

struct WatchAcceptAutostart {
    private var consumed: Set<Int> = []
    private var pending: Int?
    mutating func accept(epoch: Int) { pending = consumed.contains(epoch) ? nil : epoch }
    mutating func cancel() { pending = nil }
    mutating func attached(epoch: Int, paused: Bool) -> Bool {
        guard pending == epoch else { return false }
        pending = nil; consumed.insert(epoch)
        return paused
    }
}

struct PlaybackOpenTiming {
    let began: Double
    private(set) var source: String
    private(set) var msToSource: Double
    private var emitted = false
    init(now: Double, source: String = "resolved") { began = now; self.source = source; msToSource = 0 }
    mutating func found(source: String, now: Double) { self.source = source; msToSource = max(0, now - began) }
    mutating func firstPlayback(now: Double, ready: Bool, playing: Bool) -> [String: Any]? {
        guard !emitted, ready, playing else { return nil }
        emitted = true
        return ["source": source, "msToSource": msToSource, "msToFirstFrame": max(0, now - began)]
    }
}

@MainActor
enum StreamSourceOpening {
    static func choose<Source>(stored: Source?, probe: (Source) async -> Bool,
                               resolve: () async throws -> Source) async throws -> (source: Source, stored: Bool) {
        if let stored {
            let usable = await probe(stored)
            try Task.checkCancellation()
            if usable { return (stored, true) }
        }
        let source = try await resolve()
        try Task.checkCancellation()
        return (source, false)
    }
}

/// Renewal is bounded for each playback request, including a stored source that fails
/// after its probe succeeded but before AVPlayerItem becomes ready.
struct PlaybackSourceRecovery {
    private(set) var attempted = false
    mutating func claim() -> Bool {
        guard !attempted else { return false }
        attempted = true
        return true
    }
}
