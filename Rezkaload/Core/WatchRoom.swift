import Foundation
import Security

/// Single-room protocol engine. Call on one serial executor. Networking and scheduling live
/// outside it: tests inject a clock and call tick(), so no real sleeps or sockets are needed.
final class WatchRoom {
    typealias JSON = [String: Any]
    struct Configuration {
        var persistentCode: String?
        var reservationMS = 60_000.0
        var maxAgeMS = 43_200_000.0
        var authTimeoutMS = 10_000.0
        var burst = 20.0
        var messagesPerSecond = 10.0
        var startDelayMS = 400.0
        var maxPeers = 8
        /// A play that was sent before its sender saw a peer's pause cancels that pause
        /// (the running timeline continues as if it never happened) within this window.
        var pauseUndoMS = 3_000.0
    }
    static func startDelay(rtts: [Double?], maximum: Double = 400) -> Double {
        guard !rtts.isEmpty, rtts.allSatisfy({ $0.map { $0.isFinite && $0 >= 0 } == true }) else { return min(maximum, 400) }
        return min(maximum, max(250, min(400, (rtts.compactMap { $0 }.max() ?? 0) + 150)))
    }
    private final class Connection {
        let id: UUID
        let opened: Double
        var tokens: Double
        var lastMessage: Double
        var peer: Peer?
        var rtts: [Double] = []
        init(_ id: UUID, now: Double, burst: Double) {
            self.id = id; opened = now; tokens = burst; lastMessage = now
        }
    }
    private final class Peer {
        let id = UUID().uuidString.lowercased()
        let token: String
        let name: String
        let isHost: Bool
        var connection: UUID?
        var ready = false
        var buffering = false
        /// Joining, rejoining or dropped out of playback (player closed, source reloaded): the room
        /// does not wait for this viewer; they catch up to the running timeline on their own.
        var catchingUp = false
        /// The video is open on this device. Once nobody has it open it leaves the room.
        var viewing = false
        var duration: Double?
        var expires = Double.infinity
        init(name: String, isHost: Bool) {
            self.name = name.trimmingCharacters(in: .whitespacesAndNewlines); self.isHost = isHost
            token = WatchRoom.random(32).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
    }
    private static let errors = [
        "bad_message": "Invalid message.", "not_found": "Room or reservation not found.",
        "full": "Room is full.", "forbidden": "Action not permitted.", "stale": "State changed; use the latest snapshot.",
        "not_ready": "Both participants must be ready.", "rate_limited": "Message rate exceeded.",
        "capacity": "Server capacity reached.", "mismatch": "Media durations do not match."
    ]
    private let now: () -> Double
    private let config: Configuration
    var send: (UUID, JSON) -> Void = { _, _ in }
    var closeSocket: (UUID, UInt16) -> Void = { _, _ in }
    var didClose: (String) -> Void = { _ in }
    var requestPing: (UUID) -> Void = { _ in }
    func measuredRTT(_ id: UUID, milliseconds: Double) {
        guard milliseconds.isFinite, milliseconds >= 0, let connection = connections[id], connection.peer != nil else { return }
        connection.rtts.append(milliseconds)
        connection.rtts = Array(connection.rtts.suffix(4))
    }
    private var startDelay: Double {
        Self.startDelay(rtts: peers.filter { $0.connection != nil && !$0.catchingUp }.map {
            $0.connection.flatMap { connections[$0]?.rtts.min() }
        }, maximum: config.startDelayMS)
    }
    private var connections: [UUID: Connection] = [:]
    private var peers: [Peer] = []
    private(set) var code: String?
    private var created = 0.0
    private var lastSnapshot = 0.0
    private(set) var epoch = 0
    private(set) var barrier = 0
    private(set) var media: JSON?
    private(set) var mediaBy: String?
    private(set) var state: WatchTimeline
    private var desiredPlaying = false
    private var stopped = false
    /// The last accepted control, echoed in every snapshot: a client that sent a control skips
    /// intermediate states until it sees its own action acknowledged (last action wins).
    private(set) var lastControl: (by: String, action: String, revision: Int)?
    /// The running timeline a pause interrupted, so an unseen concurrent play can undo the pause.
    private var pauseUndo: (revision: Int, by: String, running: WatchTimeline, at: Double)?

    init(now: @escaping () -> Double, configuration: Configuration = Configuration()) {
        self.now = now; config = configuration
        state = WatchTimeline(revision: 0, paused: true, position: 0, rate: 1, at: now(), reason: "empty")
    }
    /// Construct the persistent room locally, before exposing the listener. The host
    /// authenticates with a private reservation rather than racing remote create().
    func reservePersistentHost(name: String) -> JSON? {
        guard let persistentCode = config.persistentCode, code == nil else { return nil }
        code = persistentCode; created = now(); lastSnapshot = now()
        let peer = Peer(name: name, isHost: true); peers = [peer]
        return ["type": "resume", "code": persistentCode, "participantId": peer.id, "resumeToken": peer.token]
    }
    private static func random(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        precondition(SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess)
        return Data(bytes)
    }
    @discardableResult func connected(_ id: UUID) -> Bool {
        guard !stopped, connections.count < 400 else { closeSocket(id, 1013); return false }
        connections[id] = Connection(id, now: now(), burst: config.burst)
        return true
    }
    func disconnected(_ id: UUID) {
        guard let connection = connections.removeValue(forKey: id), let peer = connection.peer,
              peer.connection == id, code != nil else { return }
        peer.connection = nil; peer.ready = false; peer.buffering = false; peer.catchingUp = true; peer.expires = now() + config.reservationMS
        // Everyone else keeps watching; a returning viewer catches up to the room.
        continueIfReady(); broadcast()
    }
    private func emit(_ id: UUID, _ fields: JSON) {
        var value = fields; value["v"] = 1; send(id, value)
    }
    private func error(_ id: UUID, _ code: String) { emit(id, ["type": "error", "code": code, "message": Self.errors[code]!]) }
    func receive(_ id: UUID, data: Data, binary: Bool = false) {
        guard !stopped, let connection = connections[id] else { return }
        if data.count > WatchProtocol.maximumPayload { closeSocket(id, 1009); return }
        let time = now()
        connection.tokens = min(config.burst, connection.tokens + (time - connection.lastMessage) / 1000 * config.messagesPerSecond)
        connection.lastMessage = time
        guard connection.tokens >= 1 else { error(id, "rate_limited"); closeSocket(id, 1008); return }
        connection.tokens -= 1
        guard !binary, let message = (try? JSONSerialization.jsonObject(with: data)) as? JSON, Self.validMessage(message), let type = message["type"] as? String else { error(id, "bad_message"); return }
        if type == "ping" { emit(id, ["type": "pong", "t0": message["t0"]!, "serverTime": now()]); return }
        if ["create", "join", "resume"].contains(type) { authenticate(connection, message); return }
        guard let peer = connection.peer, code != nil else { error(id, "forbidden"); return }
        if expire() { return }
        switch type {
        case "media":
            // The sender shares where it is (or its bookmark), so the room does not restart from 00:00.
            let descriptor = message["descriptor"] as? JSON
            let start = descriptor == nil ? 0 : max(0, Self.number(message["position"]) ?? 0)
            let limit = descriptor?["kind"] as? String == "local" ? (descriptor?["duration"] as? Double ?? .infinity) : .infinity
            setMedia(descriptor, by: peer.id, position: min(start, limit)); broadcast()
        case "ready": ready(connection, message)
        case "viewing": viewing(peer, message)
        case "control": control(connection, message)
        case "close": if peer.isHost { close(reason: "host_closed") } else { error(id, "forbidden") }
        case "leave":
            if peer.isHost { close(reason: "host_left"); return }
            connection.peer = nil; peer.connection = nil; peers.removeAll { $0 === peer }
            if !clearIfAbandoned() { continueIfReady() }
            emit(id, ["type": "closed", "reason": "left"]); closeSocket(id, 1000); broadcast()
        default: break
        }
    }
    private func authenticate(_ connection: Connection, _ message: JSON) {
        let id = connection.id
        guard connection.peer == nil else { error(id, "forbidden"); return }
        if message["type"] as? String == "create" {
            _ = expire()
            guard !stopped else { return }
            guard code == nil else { error(id, "capacity"); return }
            let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
            let raw = Self.random(12).map { alphabet[Int($0 & 31)] }
            code = config.persistentCode ?? stride(from: 0, to: 12, by: 4).map { String(raw[$0..<$0+4]) }.joined(separator: "-")
            created = now(); lastSnapshot = now(); epoch = 0; barrier = 0; media = nil; mediaBy = nil; desiredPlaying = false
            state = WatchTimeline(revision: 0, paused: true, position: 0, rate: 1, at: now(), reason: "empty")
            let peer = Peer(name: message["name"] as! String, isHost: true); peers = [peer]; attach(connection, peer)
            return
        }
        guard let code, (try? WatchProtocol.roomCode(message["code"] as! String)) == (try? WatchProtocol.roomCode(code)), !expire() else { error(id, "not_found"); return }
        if message["type"] as? String == "join" {
            // A returning viewer (same name, disconnected) replaces their own old reservation;
            // otherwise a disconnected guest is replaced only when the room is full.
            let joining = (message["name"] as! String).trimmingCharacters(in: .whitespacesAndNewlines)
            peers.removeAll { !$0.isHost && $0.connection == nil && $0.name == joining }
            if peers.count >= config.maxPeers, let stale = peers.first(where: { !$0.isHost && $0.connection == nil }) {
                peers.removeAll { $0 === stale }
            }
            guard peers.count < config.maxPeers else { error(id, "full"); return }
            let peer = Peer(name: message["name"] as! String, isHost: false); peers.append(peer); attach(connection, peer)
        } else {
            guard let peer = peers.first(where: { $0.id == message["participantId"] as? String }),
                  Self.constantTimeEqual(peer.token, message["resumeToken"] as! String), peer.connection == nil else { error(id, "forbidden"); return }
            peer.buffering = false; attach(connection, peer)
        }
    }
    private static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var difference: UInt8 = 0
        for i in x.indices { difference |= x[i] ^ y[i] }
        return difference == 0
    }
    private func attach(_ connection: Connection, _ peer: Peer) {
        connection.peer = peer; peer.connection = connection.id; peer.expires = .infinity
        peer.ready = false; peer.buffering = false
        if media == nil {
            newBarrier(); update(paused: true, reason: "empty")
        } else {
            // (Re)joining never stops the others: the newcomer loads, catches up and joins in.
            peer.catchingUp = true
        }
        var welcome = snapshot(); welcome["type"] = "welcome"; welcome["participantId"] = peer.id
        welcome["resumeToken"] = peer.token; welcome["isHost"] = peer.isHost
        emit(connection.id, welcome); requestPing(connection.id); broadcast()
    }
    private func setMedia(_ descriptor: JSON?, by id: String?, position: Double = 0) {
        media = descriptor; mediaBy = id; epoch += 1; newBarrier(); desiredPlaying = false; pauseUndo = nil
        // A new video waits for everyone; only its sender has it open so far.
        for peer in peers {
            peer.buffering = false; peer.duration = nil; peer.catchingUp = false
            peer.viewing = descriptor != nil && peer.id == id
        }
        update(paused: true, position: position, rate: 1, reason: "media")
    }
    /// The last viewer closed the video: there is nobody to join, so it leaves the room. A
    /// dropped viewer still counts until their reservation expires.
    private func clearIfAbandoned() -> Bool {
        guard media != nil, !peers.contains(where: \.viewing) else { return false }
        setMedia(nil, by: nil)
        return true
    }
    /// The video is open on this device (true) or its window was closed (false).
    private func viewing(_ peer: Peer, _ message: JSON) {
        let viewing = message["viewing"] as! Bool
        guard media != nil, message["epoch"] as? Int == epoch, peer.viewing != viewing else { return }
        peer.viewing = viewing
        if !viewing {
            // The others do not wait for someone who closed it; reopening catches up.
            peer.ready = false; peer.buffering = false; peer.catchingUp = true
            if !clearIfAbandoned() { continueIfReady() }
        }
        broadcast()
    }
    private func newBarrier() { barrier += 1; for peer in peers { peer.ready = false } }
    private var commonDuration: Double { (peers.compactMap(\.duration) + (media?["kind"] as? String == "local" ? [media!["duration"] as! Double] : [])).min() ?? .infinity }
    private var mismatch: Bool {
        if media?["kind"] as? String == "local", let duration = media?["duration"] as? Double {
            return peers.contains { $0.duration == nil || abs($0.duration! - duration) > 0.5 }
        }
        let values = peers.compactMap(\.duration)
        return (values.max() ?? 0) - (values.min() ?? 0) > 2
    }
    /// Everyone connected is ready (at least two viewers). A disconnected viewer keeps a
    /// reservation but does not hold the others back.
    /// Everyone the room waits for is ready: connected viewers that are not catching up.
    private var allReady: Bool {
        let needed = peers.filter { $0.connection != nil && !$0.catchingUp }
        return media != nil && !needed.isEmpty && needed.allSatisfy { $0.ready && !$0.buffering } && !mismatch
    }
    private func continueIfReady() {
        if state.paused && desiredPlaying && allReady { update(paused: false, at: now() + startDelay, reason: "play") }
    }
    private func update(paused: Bool? = nil, position: Double? = nil, rate: Double? = nil, at: Double? = nil, reason: String) {
        state = WatchTimeline(revision: state.revision + 1, paused: paused ?? state.paused,
                              position: position ?? min(commonDuration, state.position(at: now())), rate: rate ?? state.rate, at: at ?? now(), reason: reason)
    }
    private func ready(_ connection: Connection, _ message: JSON) {
        let id = connection.id, peer = connection.peer!
        guard message["epoch"] as? Int == epoch, message["barrier"] as? Int == barrier else { emit(id, snapshot()); error(id, "stale"); return }
        guard let media else { error(id, "not_ready"); return }
        let buffering = message["buffering"] as! Bool, reportsReady = message["ready"] as! Bool && !buffering
        // Only a viewer the room waits for can stall it; a catching-up viewer just keeps loading.
        if buffering && !peer.catchingUp && !peers.contains(where: { $0.buffering && !$0.catchingUp }) {
            newBarrier(); desiredPlaying = desiredPlaying || !state.paused; update(paused: true, reason: "buffering")
        }
        // A viewer who was ready and drops out (player closed, source reloaded, out-of-buffer
        // correction) catches up instead of stopping everyone.
        if peer.ready && !reportsReady && !buffering { peer.catchingUp = true }
        if reportsReady { peer.catchingUp = false }
        if reportsReady || buffering { peer.viewing = true }  // clients before 2.9.2 never send `viewing`
        peer.buffering = buffering
        if let duration = message["duration"] as? Double { peer.duration = duration }
        peer.ready = reportsReady
        let differs: Bool
        if media["kind"] as? String == "local" { differs = peer.duration == nil || abs(peer.duration! - (media["duration"] as! Double)) > 0.5 }
        else if let a = peer.duration { differs = peers.contains { $0 !== peer && $0.duration.map { abs(a - $0) > 2 } == true } }
        else { differs = false }
        if peer.ready && differs { peer.ready = false; error(id, "mismatch") }
        if !allReady && !state.paused { desiredPlaying = true; update(paused: true, reason: peer.buffering ? "buffering" : "waiting") }
        else { continueIfReady() }
        broadcast()
    }
    private func control(_ connection: Connection, _ message: JSON) {
        let id = connection.id, action = message["action"] as! String, peer = connection.peer!
        guard message["epoch"] as? Int == epoch else { emit(id, snapshot()); error(id, "stale"); return }
        guard media != nil else { error(id, "not_ready"); return }
        // `revision` is the last state the sender had seen. Controls are last-writer-wins; the
        // revision only tells whether the sender had seen the changes made since.
        let seen = message["revision"] as! Int
        lastControl = (peer.id, action, seen)
        switch action {
        case "pause":
            if !state.paused { pauseUndo = (state.revision + 1, peer.id, state, now()) }
            if state.paused && !desiredPlaying { break }
            desiredPlaying = false; update(paused: true, reason: "pause")
        case "play":
            if let undo = pauseUndo, undo.revision == state.revision, seen < undo.revision, undo.by != peer.id,
               now() - undo.at <= config.pauseUndoMS, allReady {
                // Pause and play crossed on the wire: the play wins and the pause never happened.
                desiredPlaying = true
                update(paused: false, position: min(commonDuration, undo.running.position(at: now())), rate: undo.running.rate, at: now(), reason: "play")
            } else if !state.paused {
                desiredPlaying = true
            } else if !allReady {
                desiredPlaying = true
                if state.reason != "waiting" { update(paused: true, reason: "waiting") }
            } else {
                desiredPlaying = true; update(paused: false, at: now() + startDelay, reason: "play")
            }
        case "seek":
            let target = message["position"] as! Double
            guard target <= commonDuration else { error(id, "bad_message"); return }
            desiredPlaying = desiredPlaying || !state.paused; newBarrier(); update(paused: true, position: target, reason: "seek")
        case "rate": update(rate: message["rate"] as? Double, at: now() + (state.paused ? 0 : startDelay), reason: "rate")
        default: return
        }
        // Always broadcast, even without a state change: it carries the sender's acknowledgement.
        broadcast()
    }
    func snapshot() -> JSON {
        ["type": "snapshot", "code": code ?? "", "serverTime": now(), "epoch": epoch, "barrier": barrier,
         "mediaBy": mediaBy as Any? ?? NSNull(),
         "media": media as Any? ?? NSNull(), "state": ["revision": state.revision, "paused": state.paused, "position": state.position, "rate": state.rate, "at": state.at, "reason": state.reason],
         "lastControl": lastControl.map { ["by": $0.by, "action": $0.action, "revision": $0.revision] as JSON } ?? NSNull(),
         "peers": peers.map { peer -> JSON in
             var value: JSON = ["id": peer.id, "name": peer.name, "isHost": peer.isHost, "connected": peer.connection != nil, "ready": peer.ready, "buffering": peer.buffering, "catchingUp": peer.catchingUp, "viewing": peer.viewing]
             if let duration = peer.duration { value["duration"] = duration }; return value
         }]
    }
    private func broadcast() {
        guard code != nil else { return }
        lastSnapshot = now(); let value = snapshot()
        for peer in peers { if let id = peer.connection { emit(id, value) } }
    }
    @discardableResult private func expire() -> Bool {
        guard code != nil else { return false }
        if config.persistentCode == nil && now() - created >= config.maxAgeMS { close(reason: "expired"); return true }
        if config.persistentCode == nil && peers.contains(where: { $0.isHost && $0.connection == nil && now() >= $0.expires }) { close(reason: "host_timeout"); return true }
        let count = peers.count
        peers.removeAll { $0.connection == nil && now() >= $0.expires && !(config.persistentCode != nil && $0.isHost) }
        if peers.count != count { _ = clearIfAbandoned(); broadcast() }
        if peers.isEmpty { close(reason: "empty"); return true }
        return false
    }
    func tick() {
        guard !stopped else { return }
        for connection in Array(connections.values) where connection.peer == nil && now() - connection.opened >= config.authTimeoutMS { closeSocket(connection.id, 1008) }
        guard code != nil, !expire() else { return }
        if now() - lastSnapshot >= (state.paused ? 5000 : 1000) { broadcast() }
    }
    func close(reason: String = "shutdown") {
        guard code != nil else { return }
        code = nil
        for peer in peers {
            if let id = peer.connection {
                connections[id]?.peer = nil; emit(id, ["type": "closed", "reason": reason]); closeSocket(id, 1000)
            }
            peer.connection = nil
        }
        peers = []; didClose(reason)
    }
    func shutdown() {
        stopped = true; close()
        for id in Array(connections.keys) { closeSocket(id, 1001) }
        connections.removeAll()
    }

    // Strict JSON validation uses NSNumber type identity: JSON booleans must never pass as 0/1.
    private static func number(_ value: Any?) -> Double? {
        guard let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(), value.doubleValue.isFinite else { return nil }
        return value.doubleValue
    }
    private static func integer(_ value: Any?) -> Bool { guard let n = number(value) else { return false }; return n >= 0 && n <= 9_007_199_254_740_991 && n.rounded() == n }
    private static func boolean(_ value: Any?) -> Bool { guard let n = value as? NSNumber else { return false }; return CFGetTypeID(n) == CFBooleanGetTypeID() }
    private static func duration(_ value: Any?) -> Bool { number(value).map { $0 > 0 && $0 <= 604800 } ?? false }
    private static func text(_ value: Any?, _ max: Int) -> Bool { (value as? String).map { WatchProtocol.validText($0, maximum: max) } ?? false }
    private static func exact(_ value: JSON, _ keys: [String]) -> Bool { Set(value.keys).isSubset(of: Set(keys)) }
    static func validDescriptor(_ value: JSON) -> Bool {
        guard text(value["title"], 300) else { return false }
        if value["kind"] as? String == "local" {
            return exact(value, ["kind", "title", "duration", "fingerprint"]) && duration(value["duration"])
                && (value["fingerprint"] as? String)?.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil
        }
        guard value["kind"] as? String == "catalog", exact(value, ["kind", "pageURL", "title", "year", "folderTitles", "voiceTitle", "qualityHeight", "stream"]),
              let raw = value["pageURL"] as? String, raw.utf16.count <= 2048, !raw.contains(where: \.isWhitespace), !raw.contains("\\"), !raw.contains("?"), !raw.contains("#"),
              raw.removingPercentEncoding != nil, let url = URL(string: raw),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host?.isEmpty == false,
              url.user == nil, url.password == nil,
              url.path.range(of: "(?:^|/)embed(?:/|$)|\\.(?:m3u8|mp4|webm|mkv|mpd)(?:/|$)", options: [.regularExpression, .caseInsensitive]) == nil,
              let folders = value["folderTitles"] as? [Any], folders.count <= 16, folders.allSatisfy({ text($0, 160) }),
              integer(value["qualityHeight"]), number(value["qualityHeight"])! <= 8640,
              let bytes = try? JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes]), bytes.count <= 14 * 1024 else { return false }
        let year = value["year"], voice = value["voiceTitle"]
        return (value["stream"] == nil || validStream(value["stream"]))
            && (year == nil || year as? String == "" || text(year, 100) || (integer(year) && number(year)! <= 9999))
            && (voice == nil || voice as? String == "" || text(voice, 160))
    }
    private static func validStream(_ value: Any?) -> Bool {
        guard let hint = value as? JSON, exact(hint, ["url", "referer", "duration", "subtitles"]),
              let url = hint["url"] as? String, WatchProtocol.validStreamURL(url),
              hint["referer"] == nil || (hint["referer"] as? String).map({ WatchProtocol.validStreamURL($0, maximum: 2048) }) == true,
              hint["duration"] == nil || duration(hint["duration"]) else { return false }
        if let subtitles = hint["subtitles"] {
            guard let tracks = subtitles as? [JSON], tracks.count <= 8 else { return false }
            return tracks.allSatisfy { exact($0, ["label", "url"]) && text($0["label"], 160)
                && ($0["url"] as? String).map({ WatchProtocol.validStreamURL($0) }) == true }
        }
        return true
    }
    private static func validMessage(_ m: JSON) -> Bool {
        guard number(m["v"]) == 1, let type = m["type"] as? String else { return false }
        func keys(_ fields: String...) -> Bool { exact(m, ["v", "type"] + fields) }
        func code() -> Bool { (m["code"] as? String).flatMap { try? WatchProtocol.roomCode($0) } != nil }
        switch type {
        case "create": return keys("name") && text(m["name"], 80)
        case "join": return keys("code", "name") && code() && text(m["name"], 80)
        case "resume": return keys("code", "participantId", "resumeToken") && code()
            && (m["participantId"] as? String)?.range(of: "^[0-9a-f-]{36}$", options: .regularExpression) != nil
            && (m["resumeToken"] as? String)?.range(of: "^[A-Za-z0-9_-]{43}$", options: .regularExpression) != nil
        case "ping": return keys("t0") && (number(m["t0"]).map { $0 >= 0 } ?? false)
        case "media": return keys("descriptor", "position") && (m["descriptor"] is NSNull || (m["descriptor"] as? JSON).map(validDescriptor) == true)
            && (m["position"] == nil || (number(m["position"]).map { $0 >= 0 && $0 <= 604800 } ?? false))
        case "ready": return keys("epoch", "barrier", "ready", "buffering", "duration") && integer(m["epoch"]) && integer(m["barrier"]) && boolean(m["ready"]) && boolean(m["buffering"]) && (m["duration"] == nil || duration(m["duration"]))
        case "control":
            guard keys("epoch", "revision", "action", "position", "rate"), integer(m["epoch"]), integer(m["revision"]), let action = m["action"] as? String, ["play", "pause", "seek", "rate"].contains(action) else { return false }
            return (action == "seek" ? number(m["position"]).map { $0 >= 0 } == true : m["position"] == nil)
                && (action == "rate" ? number(m["rate"]).map { (0.5...2).contains($0) } == true : m["rate"] == nil)
        case "viewing": return keys("epoch", "viewing") && integer(m["epoch"]) && boolean(m["viewing"])
        case "leave", "close": return keys()
        default: return false
        }
    }
}
