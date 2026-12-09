import AVFoundation
import Foundation
import CryptoKit
import Network

/// Protocol v1 contains durable media identities only, never a playable CDN URL or local path.
enum WatchProtocol {
    static let maximumPayload = 16 * 1024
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
                  pageURL == nil, year == nil, folderTitles == nil, voiceTitle == nil, qualityHeight == nil else {
                throw WatchFailure("Некорректное описание локального видео.")
            }
        } else { throw WatchFailure("Неизвестный тип видео.") }
    }
}

/// Pure readiness latch shared in semantics with the Windows client. `now` is
/// monotonic milliseconds; media positions and buffered ranges are seconds.
struct WatchReadiness {
    private(set) var ready = false
    private(set) var playableSince: Double?
    private var latched = false

    /// A short playability dip keeps the latch; only an explicit reset (a new value on
    /// stall/seek/barrier) re-arms the buffered-ahead threshold.
    mutating func update(playable: Bool, position: Double, duration: Double,
                         ranges: [ClosedRange<Double>], now: Double) -> Bool {
        latched = latched || ready
        guard playable else { ready = false; playableSince = nil; return false }
        if latched { ready = true; return true }
        if playableSince == nil { playableSince = now }
        var end = position
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if range.lowerBound <= end + 0.05, range.upperBound >= position { end = max(end, range.upperBound) }
        }
        let enough = end - position >= 10 || (duration > 0 && end >= duration - 0.25)
        ready = ready || enough || now - playableSince! >= 8_000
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
    func correction(localPosition: Double, serverTime: Double) -> Correction {
        let target = position(at: serverTime)
        let drift = target - localPosition
        if abs(drift) > 0.8 || (paused && abs(drift) > 0.12) { return .seek(target) }
        if !paused, serverTime >= at, abs(drift) >= 0.12 { return .rate(rate * (drift > 0 ? 1.03 : 0.97)) }
        return .none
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
}

/// Lowest-RTT sample from a bounded window avoids queueing-delay bias.
struct WatchClock {
    private var samples: [(rtt: Double, offset: Double)] = []
    var offset: Double { samples.min(by: { $0.rtt < $1.rtt })?.offset ?? 0 }
    var hasSample: Bool { !samples.isEmpty }
    mutating func record(sent: Double, received: Double, server: Double) {
        guard sent.isFinite, received.isFinite, server.isFinite, received >= sent, received - sent < 10_000 else { return }
        samples.append((received - sent, server - (sent + received) / 2))
        if samples.count > 8 { samples.removeFirst() }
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
    var state: WatchTimeline?
    var peers: [WatchPeer]?
}

/// AVKit and keyboard transport share this interception point. With no handler the
/// superclass retains all solo playback semantics. Remote writes never re-enter it.
final class RoomAwarePlayer: AVPlayer {
    var roomControl: ((String, Double?) -> Void)? { didSet { configureFallback() } }
    private var jumpObserver: NSObjectProtocol?
    private var statusObserver: NSKeyValueObservation?
    private var remoteSeeking = false
    private var expectedRate: Float = 0
    private var referencePosition = 0.0
    private var referenceUptime = ProcessInfo.processInfo.systemUptime
    private var expectedPosition: Double {
        referencePosition + (ProcessInfo.processInfo.systemUptime - referenceUptime) * Double(expectedRate)
    }
    private func anchor(_ position: Double? = nil) {
        referencePosition = position ?? currentTime().seconds
        referenceUptime = ProcessInfo.processInfo.systemUptime
    }
    private func configureFallback() {
        if let jumpObserver { NotificationCenter.default.removeObserver(jumpObserver) }
        statusObserver = nil; jumpObserver = nil
        guard roomControl != nil else { return }
        anchor(); expectedRate = super.rate
        jumpObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemTimeJumped, object: nil, queue: .main) { [weak self] note in
            guard let self, let item = note.object as? AVPlayerItem, item === self.currentItem,
                  !self.applyingSuper, !self.remoteSeeking, self.roomControl != nil else { return }
            let position = self.currentTime().seconds
            guard position.isFinite, abs(position - self.expectedPosition) > 0.005 else { return }
            let authoritative = self.expectedPosition
            self.interception?("fallback.timeJumped")
            _ = self.scrub(to: CMTime(seconds: position, preferredTimescale: 600))
            self.remoteSeek(to: CMTime(seconds: max(0, authoritative), preferredTimescale: 600)) { _ in }
        }
        statusObserver = observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            guard let self, !self.applyingSuper, !self.remoteSeeking, self.roomControl != nil else { return }
            let actual = self.rate
            guard abs(actual - self.expectedRate) > 0.001 else { return }
            self.interception?("fallback.timeControlStatus")
            self.roomControl?(actual == 0 ? "pause" : "play", nil)
        }
    }
    deinit {
        scrub?.cancel(); scrubCompletion?(false)
        if let jumpObserver { NotificationCenter.default.removeObserver(jumpObserver) }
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
    func remoteRate(_ value: Float) { anchor(); expectedRate = value; applyingSuper = true; defer { applyingSuper = false }; super.rate = value }
    func remoteSeek(to time: CMTime, completion: @escaping (Bool) -> Void) {
        applyingSuper = true; remoteSeeking = true; anchor(time.seconds)
        defer { applyingSuper = false }
        let generation = remoteGeneration, revision = remoteRevision
        super.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] success in
            if let self, self.remoteGeneration == generation, self.remoteRevision == revision {
                self.anchor(); self.remoteSeeking = false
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
