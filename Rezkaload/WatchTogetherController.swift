import AppKit
import AVFoundation
import Combine
import Foundation
import Security

/// One native socket and timeline owner for the whole app. Credentials never enter defaults or views.
@MainActor
final class WatchTogetherController: ObservableObject {
    @Published var server: String
    @Published var name: String
    @Published var showsSheet = false
    /// The same room panel in the main window, so it never needs an empty player window.
    @Published var showsMainSheet = false
    @Published private(set) var partnerName: String?
    private var startupTask: Task<Void, Never>?
    @Published private(set) var code: String?
    @Published private(set) var isHost = false
    @Published private(set) var connected = false
    @Published private(set) var isActive = false
    @Published private(set) var status = "Собеседник ещё не приглашён"
    @Published private(set) var error: String?
    @Published private(set) var media: WatchMedia?
    @Published private(set) var mediaBy: String?
    @Published private(set) var offerOpening = false
    @Published private(set) var offerError: String?
    @Published private(set) var offerDismissed = false
    @Published private(set) var offerFulfilled = false
    private let preparation = WatchPreparation<Int, (StreamItem, Bool)>()
    private var acceptAutostart = WatchAcceptAutostart()
    private var acceptedAt: Double?
    private var firstReady = false
    private var firstStart = false
    private var expiredHintEpoch: Int?
    private var usingHint = false
    private var hintFallbackUsed = false
    private var offerRequestID = UUID()
    private var openOfferedPlayer: (() -> Void)?
    @Published private(set) var peers: [WatchPeer] = []
    @Published private(set) var timeline: WatchTimeline?
    @Published private(set) var position = 0.0
    @Published private(set) var hostedAddress: String?
    @Published private(set) var startingHost = false
    private var roomHost: WatchHost?
    private var hostTask: Task<Void, Never>?
    private var terminationObservation: AnyCancellable?

    let player: PlayerViewModel
    private let defaults: UserDefaults
    private var session: URLSession?
    private var socket: URLSessionWebSocketTask?
    private var endpoint: URL?
    private var participantID: String?
    private var resumeToken: String?
    private var epoch = -1
    private var barrier = -1
    private var clock = WatchClock()
    private var generation = UUID()
    private var playerGeneration = UUID()
    private var applyID = UUID()
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var tickTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var authTask: Task<Void, Never>?
    private var sourceTask: Task<Void, Never>?
    private var applyTask: Task<Void, Never>?
    private var sendTask: Task<Void, Never>?
    private var attempts = 0
    private var acceptedItem: AVPlayerItem?
    private var matchedLocalURL: URL?
    private var pendingLocalURL: URL?
    private var pendingCatalogItem: AVPlayerItem?
    private var pendingCatalogMedia: WatchMedia?
    private var alignedBarrier = -1
    private var lastReadiness: String?
    private var readiness = WatchReadiness()
    private var stallStartedAt: Double?
    private var playbackWarning = false
    private var applyingRemote = false
    private var lastMessageAt = 0.0
    private var lastPongAt = 0.0
    private var connectedAt = 0.0
    private var scheduledStart = false
    private var lastEndRevision: Int?
    // Tight sync state: smoothed error, correction hysteresis, in-buffer local seeks,
    // playhead progress (stall detection with AVFoundation waiting disabled), started revision.
    private var syncError: Double?
    private var correcting = false
    private var localSeekUntil: Double?
    private var progressPosition = 0.0
    private var progressAt = 0.0
    private var handledStall: TimeInterval?
    private var stalledLocally = false
    private var startedRevision: Int?
    private var lastSample = 0.0
    private var playAfterRate: Double?
    /// The control this client sent and has not yet seen acknowledged: until then, other
    /// participants' intermediate states are skipped, so the last action wins without flicker.
    private var pendingControl: (action: String, revision: Int, at: Double)?
    /// A revision that continues playback already running here (no pause before its start).
    private var continuingRevision: Int?
    private var pendingCatalogResolving = false
    /// A preroll in flight for this running revision, and when it began.
    private var prerolling: (revision: Int, at: Double, target: Double)?
    /// In-buffer correction seeks: when the last one ran (cooldown) and how long they take (lead).
    private var lastLocalSeekAt = -Double.infinity
    private var seekLead = 0.15
    /// How far ahead of a running room a (re)joining player waits, so it is loaded when the room
    /// arrives; grows when the room overtakes it.
    private var catchUpLead = 4.0
    /// The player window is closed: this viewer stepped away, the others keep watching.
    @Published private(set) var away = false
    private var viewingReport = WatchViewingReport()
    /// A host-time start is scheduled: until then AVPlayer reports a rate but the frame stands still.
    private var hostStartAt: Double?
    static let maximumPeers = 8
    static let pendingControlTimeoutMS = 1_500.0
    private var localPanel: NSOpenPanel?
    private var sleepObservation: AnyCancellable?
    // A stable local Unix clock based on monotonic elapsed, unaffected by NTP adjustments.
    private let wallOrigin = Date().timeIntervalSince1970 * 1000
    private let uptimeOrigin = ProcessInfo.processInfo.systemUptime
    private var now: Double { wallOrigin + (ProcessInfo.processInfo.systemUptime - uptimeOrigin) * 1000 }
    private var serverNow: Double { clock.serverTime(local: now) }

    init(player: PlayerViewModel, defaults: UserDefaults = .standard) {
        self.player = player
        self.defaults = defaults
        server = defaults.string(forKey: "watch.server") ?? ""
        name = defaults.string(forKey: "watch.name") ?? NSFullUserName()
        partnerName = defaults.string(forKey: "watch.partner")
        player.onSoloPlayback = { [weak self] in
            guard let self else { return }
            self.watchAlone(removeFromRoom: self.sharedByMe)
        }
        player.watchControl = { [weak self] action, value in self?.control(action, value: value) }
        player.watchAway = { [weak self] away in self?.setAway(away) }
        player.watchSourceFailed = { [weak self] in
            guard let self, self.player.watchManaged, !self.firstReady, let media = self.media else { return false }
            if self.usingHint, !self.hintFallbackUsed {
                self.hintFallbackUsed = true; self.usingHint = false
                self.load(media, allowHint: false)
                return true
            }
            if self.hintFallbackUsed {
                self.player.showWatchSourceFailure()
                return true
            }
            return false
        }
        startupTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if self.defaults.bool(forKey: "watch.enabled"), !self.isActive, !self.startingHost {
                    if TailscaleAddress.current() != nil { self.createOnThisMac() }
                    else { self.status = "Включите Tailscale" }
                }
                try? await Task.sleep(for: .seconds(10))
            }
        }
        terminationObservation = NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.leave(closeRoom: true) }
            }
    }

    private func observeSleep() {
        let workspace = NSWorkspace.shared.notificationCenter
        sleepObservation = workspace.publisher(for: NSWorkspace.willSleepNotification)
            .merge(with: workspace.publisher(for: NSWorkspace.didWakeNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.disconnected() }
            }
    }

    deinit {
        receiveTask?.cancel(); pingTask?.cancel(); tickTask?.cancel(); retryTask?.cancel()
        authTask?.cancel(); sourceTask?.cancel(); applyTask?.cancel(); sendTask?.cancel()
        socket?.cancel(with: .goingAway, reason: nil)
        session?.invalidateAndCancel()
        startupTask?.cancel(); hostTask?.cancel(); roomHost?.stop()
    }

    var formattedCode: String {
        guard let code else { return "" }
        let chars = Array(code)
        return stride(from: 0, to: chars.count, by: 4).map { String(chars[$0..<min($0 + 4, chars.count)]) }.joined(separator: "-")
    }
    var canControl: Bool { connected && media != nil && acceptedItem === player.player.currentItem && acceptedItem != nil }
    var localChoiceNeeded: Bool {
        media?.kind == "local" && (matchedLocalURL == nil || acceptedItem !== player.player.currentItem)
    }
    var commonDuration: Double { peers.compactMap(\.duration).filter { $0.isFinite && $0 > 0 }.min() ?? player.duration ?? 0 }

    private var others: [WatchPeer] { peers.filter { $0.id != participantID } }
    var partnerStatus: String {
        guard let partnerName else { return "Собеседник ещё не подключился" }
        let online = others.filter(\.connected)
        guard !online.isEmpty else { return "\(partnerName) не в сети" }
        if media != nil, let waiting = online.first(where: { $0.watching && !$0.ready }) { return "Ждём \(waiting.name)" }
        let offline = others.filter { !$0.connected }.map(\.name)
        return "Вместе с \(online.map(\.name).joined(separator: ", "))" + (offline.isEmpty ? "" : " · не в сети: \(offline.joined(separator: ", "))")
    }
    var hostsRoom: Bool { roomHost != nil || startingHost || (isActive && isHost) }
    var canShare: Bool { partnerName != nil || connected }
    /// An offer makes sense only while somebody else is watching the film right now.
    var showsOffer: Bool { media != nil && mediaBy != participantID && others.contains(where: \.watching) && !offerDismissed && !offerFulfilled }
    var offerSender: String { peers.first { $0.id == mediaBy }?.name ?? "Собеседник" }
    var currentIsShared: Bool { media != nil && player.watchManaged }
    /// The room is showing this card right now: opening it again rejoins the room where it is,
    /// instead of starting it alone (or re-sharing it from an old bookmark).
    func isShowing(_ spec: DownloadSpec?) -> Bool {
        guard let spec, let media, media.kind == "catalog", currentIsShared,
              let page = try? WatchProtocol.pageURL(spec.pageURL) else { return false }
        return media.pageURL == page && (media.folderTitles ?? []) == spec.folderTitles
            && (media.voiceTitle ?? "") == (spec.voiceTitle ?? "") && media.qualityHeight == spec.qualityHeight
    }
    /// The video in the room was shared by this participant.
    var sharedByMe: Bool { media != nil && mediaBy != nil && mediaBy == participantID }
    /// «Смотреть одному» from the gear menu removes the video from the room for everyone.
    /// Starting some other video alone (`removeFromRoom: false`) only steps out of a video the
    /// partner shared: they keep watching, and this Mac can rejoin later.
    func watchAlone(removeFromRoom: Bool = true) {
        guard connected, media != nil else { return }
        player.setWatchManaged(false); acceptedItem = nil; cancelApply()
        preparation.cancel(); acceptAutostart.cancel(); offerDismissed = true
        sourceTask?.cancel(); sourceTask = nil; offerRequestID = UUID(); usingHint = false; offerOpening = false
        if removeFromRoom { send(["type": "media", "descriptor": NSNull()]) }
        else { reportReady(false, buffering: false) }
    }
    /// What the library shows while this Mac is in a room. The room outlives the player
    /// window: a host who stepped away still sees the others watching and can come back.
    struct LiveSession {
        let title: String
        let detail: String
        let playing: Bool
        let position: Double
    }
    var liveSession: LiveSession? {
        guard isActive, connected, let media, let timeline else { return nil }
        let others = peers.filter { $0.id != participantID }
        let online = others.filter(\.connected)
        let playing = !timeline.paused
        // Someone who closed the video is still in the room, but is not watching it.
        let names = online.filter(\.watching).map(\.name)
        let detail: String
        if online.isEmpty {
            detail = "Собеседник не в сети"
        } else if names.isEmpty {
            detail = "Собеседник закрыл фильм"
        } else if let waiting = online.first(where: { $0.watching && $0.catchingUp != true && (!$0.ready || $0.buffering) }) {
            detail = "Ждём \(waiting.name)"
        } else if isHost {
            // The creator sees who keeps watching after this Mac closed the player.
            detail = "\(playing ? "Смотрит" : "На паузе") \(names.joined(separator: ", "))"
        } else {
            detail = "Вместе с \(names.joined(separator: ", "))" + (playing ? "" : " · пауза")
        }
        return LiveSession(title: media.title, detail: detail, playing: playing,
                           position: max(0, timeline.position(at: serverNow)))
    }
    /// Back into the player from the library row: reopen the room where it is now.
    /// A viewer that had stepped away with «Смотреть одному» re-resolves the shared video.
    func rejoinPlayer() {
        guard connected, let media else { return }
        if player.watchManaged, acceptedItem != nil, acceptedItem === player.player.currentItem { return }
        player.setWatchManaged(true)
        if media.kind == "local", let matchedLocalURL { verifyLocal(matchedLocalURL, descriptor: media, epoch: epoch) }
        else { retryMedia() }
    }
    func disable() { defaults.set(false, forKey: "watch.enabled"); leave(closeRoom: true) }
    func forgetPartner() {
        do { try WatchPartnerSecret.remove() }
        catch { self.error = "Не удалось удалить приглашение из Связки ключей. Попробуйте ещё раз."; return }
        leave(closeRoom: true)
        partnerName = nil; defaults.removeObject(forKey: "watch.partner")
        // The old listener drains before a fresh invitation is admitted.
        Task { try? await Task.sleep(for: .seconds(1.3)); createOnThisMac() }
    }

    func createOnThisMac() {
        guard !isActive, !startingHost else { return }
        guard WatchProtocol.validText(name.trimmingCharacters(in: .whitespacesAndNewlines), maximum: 80) else {
            error = "Введите имя (до 80 символов, без управляющих знаков)."; return
        }
        startingHost = true; error = nil
        let savedCode: String
        do { savedCode = try WatchPartnerSecret.loadOrCreate() }
        catch { startingHost = false; self.error = "Не удалось сохранить приглашение в Связке ключей."; return }
        defaults.set(true, forKey: "watch.enabled")
        let host = WatchHost(persistentCode: savedCode, hostName: name); roomHost = host
        host.onFailure = { [weak self, weak host] message in
            Task { @MainActor in
                guard let self, let host, self.roomHost === host else { return }
                self.finish(message: message)
            }
        }
        hostTask = Task { [weak self, host] in
            do {
                let url = try await host.start()
                guard !Task.isCancelled, let self else { host.stop(); return }
                self.startingHost = false
                self.hostedAddress = "\(url.host!):\(url.port!)"
                self.server = url.absoluteString
                self.connect()
                if !self.isActive { host.stop(); self.roomHost = nil; self.hostedAddress = nil }
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.startingHost = false; self.roomHost = nil; self.hostedAddress = nil
                self.error = error.localizedDescription
            }
        }
    }

    func connect(code input: String? = nil) {
        guard !isActive, !startingHost else { return }
        do {
            let invitation = try WatchProtocol.parseInvite(server)
            let endpoint = invitation.endpoint
            let displayName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard WatchProtocol.validText(displayName, maximum: 80) else { throw WatchFailure("Введите имя (до 80 символов, без управляющих знаков).") }
            let room = try invitation.code ?? input.map(WatchProtocol.roomCode)
            // Our own room is reached over loopback; the invitation keeps the Tailscale address.
            self.endpoint = roomHost?.ownerURL ?? endpoint
            defaults.set(endpoint.absoluteString, forKey: "watch.server")
            defaults.set(displayName, forKey: "watch.name")
            name = displayName; server = endpoint.absoluteString
            error = nil; isActive = true; attempts = 0
            observeSleep()
            status = "Подключение…"
            openSocket(auth: roomHost?.ownerCredentials ?? room.map { ["type": "join", "code": $0, "name": displayName] } ?? ["type": "create", "name": displayName])
            startTick()
        } catch { self.error = error.localizedDescription }
    }

    private func openSocket(auth: [String: Any]) {
        guard let endpoint, isActive else { return }
        generation = UUID()
        playerGeneration = UUID()
        player.player.tagRemote(generation: playerGeneration, revision: -1)
        let id = generation
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 12
        // Socket liveness is checked by app ping/pong, not a short whole-resource timeout.
        configuration.timeoutIntervalForResource = 12 * 60 * 60
        lastMessageAt = now; lastPongAt = now
        let session = URLSession(configuration: configuration)
        let socket = session.webSocketTask(with: endpoint)
        socket.maximumMessageSize = WatchProtocol.maximumPayload
        self.session = session; self.socket = socket
        socket.resume()
        send(auth)
        receiveTask = Task { [weak self, socket] in
            do {
                while !Task.isCancelled {
                    let frame = try await socket.receive()
                    guard let self, self.generation == id else { return }
                    let data: Data
                    switch frame {
                    case .string(let text): data = Data(text.utf8)
                    case .data(let bytes): data = bytes
                    @unknown default: throw WatchFailure("Неизвестное сообщение сервера.")
                    }
                    guard data.count <= WatchProtocol.maximumPayload else { throw WatchFailure("Слишком большое сообщение сервера.") }
                    let message = try JSONDecoder().decode(WatchMessage.self, from: data)
                    try self.receive(message)
                }
            } catch {
                guard let self, self.generation == id, !Task.isCancelled else { return }
                if let failure = error as? WatchFailure { self.finish(message: failure.message) }
                else if error is DecodingError { self.finish(message: "Сервер прислал несовместимые данные. Проверьте версию сервера.") }
                else { self.disconnected() }
            }
        }
        authTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled, let self, self.generation == id, !self.connected else { return }
            self.disconnected()
        }
    }

    private func send(_ fields: [String: Any]) {
        guard let socket, isActive else { return }
        var fields = fields; fields["v"] = 1
        guard let data = try? JSONSerialization.data(withJSONObject: fields), data.count <= WatchProtocol.maximumPayload,
              let text = String(data: data, encoding: .utf8) else { error = "Сообщение превышает допустимый размер."; return }
        let id = generation
        let previous = sendTask
        sendTask = Task { [weak self, socket] in
            await previous?.value
            guard !Task.isCancelled, let self, self.generation == id else { return }
            do { try await socket.send(.string(text)) }
            catch { if self.generation == id { self.disconnected() } }
        }
    }

    private func receive(_ message: WatchMessage) throws {
        lastMessageAt = now
        guard message.v == 1 else { throw WatchFailure("Несовместимая версия сервера.") }
        switch message.type {
        case "welcome", "snapshot":
            guard let nextEpoch = message.epoch, nextEpoch >= 0, let nextBarrier = message.barrier, nextBarrier >= 0,
                  let state = message.state, state.isValid, let peers = message.peers, peers.count <= Self.maximumPeers,
                  let room = message.code else { throw WatchFailure("Некорректное состояние комнаты.") }
            let normalizedRoom = try WatchProtocol.roomCode(room)
            try message.media?.validate()
            if message.type == "snapshot", !connected || code != normalizedRoom { throw WatchFailure("Получено состояние другой комнаты.") }
            if message.type == "welcome" {
                guard let token = message.resumeToken, token.utf8.count == 43,
                      token.allSatisfy({ $0.isASCII && ( $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }),
                      let id = message.participantId, UUID(uuidString: id) != nil,
                      let host = message.isHost else { throw WatchFailure("Нет данных подключения.") }
                resumeToken = token; participantID = id; isHost = host; code = normalizedRoom
                connected = true; connectedAt = now; authTask?.cancel(); retryTask?.cancel()
                status = "Подключено"; error = nil
                viewingReport.reset()
                startPing()
            }
            guard nextEpoch >= epoch else { return }
            // Last action wins: while our own control is in flight, skip other participants'
            // intermediate states (e.g. a pause that crossed our play) instead of applying them.
            if let pending = pendingControl, nextEpoch == epoch, message.type == "snapshot" {
                if let ack = message.lastControl, ack.by == participantID, ack.action == pending.action, ack.revision >= pending.revision {
                    pendingControl = nil
                } else if now - pending.at < Self.pendingControlTimeoutMS {
                    WatchLog.shared.write("skip", ["revision": state.revision, "reason": state.reason, "pending": pending.action])
                    self.peers = peers; return
                } else { pendingControl = nil }
            }
            if nextEpoch == epoch, let timeline, state.revision < timeline.revision { return }
            if nextEpoch == epoch, nextBarrier < barrier || message.media != media { throw WatchFailure("Нарушен порядок обновления видео.") }
            let newMedia = nextEpoch != epoch
            let newBarrier = newMedia || nextBarrier != barrier
            let newRevision = newMedia || state.revision != timeline?.revision
            if newMedia {
                expiredHintEpoch = nil
                preparation.cancel(); acceptAutostart.cancel()
                pendingControl = nil; catchUpLead = message.media?.kind == "local" ? 1 : 4
                playerGeneration = UUID()
                player.player.tagRemote(generation: playerGeneration, revision: state.revision)
                sourceTask?.cancel(); sourceTask = nil
                let previousPanel = localPanel; localPanel = nil; previousPanel?.cancel(nil)
                cancelApply()
                acceptedItem = nil; matchedLocalURL = nil
                if player.watchManaged { player.player.remotePause() }
                media = message.media
                mediaBy = message.mediaBy
                epoch = nextEpoch
                // «Away» belongs to the previous video; the next one starts with this viewer present.
                away = false; viewingReport.reset()
                offerRequestID = UUID(); offerOpening = false; offerError = nil; offerDismissed = false; offerFulfilled = false
                acceptedAt = nil; firstReady = false; firstStart = false; usingHint = false; hintFallbackUsed = false; openOfferedPlayer = nil
                if let descriptor = message.media {
                    let mine = mediaBy == participantID
                    if !mine { player.recordWatchMedia(descriptor) }
                    if mine, descriptor == pendingCatalogMedia, let item = pendingCatalogItem, item === player.player.currentItem {
                        acceptedItem = item; pendingCatalogItem = nil; pendingCatalogMedia = nil
                        player.setWatchManaged(true); player.followRoom(); offerFulfilled = true
                    } else if mine, descriptor == pendingCatalogMedia, pendingCatalogResolving, player.isRefreshingSource {
                        // The player is resolving this same card itself (history item); tick() accepts it.
                        pendingCatalogMedia = nil
                        // Already managed by the row's explicit share action. Do not cancel its resolver.
                        offerFulfilled = true
                        player.setWatchManaged(true); player.followRoom()
                    } else if mine {
                        offerFulfilled = true; player.setWatchManaged(true); load(descriptor)
                    } else if let spec = descriptor.downloadSpec, let current = player.watchSpec,
                              spec.matchesWatchIdentity(current, includingQuality: false),
                              player.isWindowOpen || player.isFloating,
                              let item = player.player.currentItem, item.status != .failed,
                              !(player.localVideoURL != nil && (current.startTime ?? 0) > 0) {
                        acceptedItem = item; offerFulfilled = true; player.setWatchManaged(true); player.followRoom()
                    } else {
                        if player.watchManaged { player.setWatchManaged(false) }
                        WatchLog.shared.write("offer")
                    }
                    pendingCatalogResolving = false
                }
            }
            self.peers = peers; timeline = state
            player.player.tagRemote(generation: playerGeneration, revision: state.revision)
            if newMedia, message.media == nil { player.setWatchManaged(false) }
            let names = peers.filter { $0.id != participantID }.map(\.name)
            if !names.isEmpty {
                let joined = names.joined(separator: ", ")
                partnerName = joined; defaults.set(joined, forKey: "watch.partner")
            }
            if newBarrier || newRevision {
                WatchLog.shared.write("state", ["revision": state.revision, "barrier": nextBarrier, "paused": state.paused, "reason": state.reason,
                                                "position": state.position, "startsInMs": state.at - serverNow])
                syncError = nil; correcting = false; localSeekUntil = nil
            }
            if newBarrier {
                barrier = nextBarrier; alignedBarrier = -1; lastReadiness = nil
                readiness = WatchReadiness(); stallStartedAt = nil
                cancelApply(); if player.watchManaged { player.player.remotePause() }
            } else if newRevision { cancelApply() }
            // Playback already running here continues into a new running revision (a crossed
            // pause that was undone, a rate change) instead of pausing until its start instant.
            if newRevision, !newBarrier, !state.paused, player.watchManaged, player.player.rate > 0 { continuingRevision = state.revision }
            else if newRevision || newBarrier { continuingRevision = nil }
            let online = peers.filter { $0.id != participantID && $0.connected }
            let loading = online.first { $0.buffering }
            let syncing = online.first { $0.watching && !$0.ready }
            status = online.isEmpty ? "Ожидаем участников"
                : !state.paused ? "Смотрим вместе"
                : loading != nil ? "Ждём \(loading!.name): загрузка видео"
                : syncing != nil && ["waiting", "buffering", "seek", "joined", "disconnect"].contains(state.reason) ? "Ждём \(syncing!.name): синхронизация"
                : "Общая пауза"
            if let rate = playAfterRate, abs(state.rate - rate) < 0.001 {
                playAfterRate = nil
                if state.paused { control("play") }
            }
            if newMedia, showsOffer, media?.kind == "catalog", !offerOpening, let descriptor = media {
                _ = prepareOffer(descriptor)
            }
            tick()
        case "pong":
            if let t0 = message.t0, let time = message.serverTime {
                clock.record(sent: t0, received: now, server: time)
                lastPongAt = now
                // A better clock sample may change the pending scheduled start deadline.
                if scheduledStart { cancelApply() }
                tick()
            }
        case "closed":
            finish(message: "Комната закрыта. Можно создать новую.")
        case "error":
            let code = message.code ?? "bad_message"
            if ["stale", "not_ready", "bad_message"].contains(code) { pendingControl = nil }
            if ["not_found", "forbidden", "full", "capacity", "bad_message"].contains(code) {
                finish(message: code == "not_found" ? "Комната не найдена. Создайте новую." : "Подключение отклонено (\(code)).")
            } else if code != "stale" {
                error = code == "mismatch" ? "Длительности видео не совпадают. Откройте одинаковую версию видео." : "Команда отклонена (\(code))."
                if code == "mismatch" { player.player.remotePause() }
            }
        default: break
        }
    }

    private func startPing() {
        pingTask?.cancel()
        let id = generation
        pingTask = Task { [weak self] in
            var burst = 0
            while !Task.isCancelled {
                guard let self, self.generation == id, self.connected else { return }
                self.send(["type": "ping", "t0": self.now])
                self.socket?.sendPing { [weak self] error in
                    if error != nil { Task { @MainActor in if self?.generation == id { self?.disconnected() } } }
                }
                // Clock sync: a burst of five 200 ms apart after (re)connecting, then 1 Hz.
                burst += 1
                try? await Task.sleep(for: .milliseconds(burst < 5 ? 200 : 1_000))
            }
        }
    }

    private func startTick() {
        tickTask?.cancel()
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.tick()
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    private func tick() {
        guard isActive else { return }
        let av = player.player
        let current = av.currentTime().seconds
        if current.isFinite { position = max(0, current) }
        if connected, (now - lastMessageAt > 12_000 || now - lastPongAt > 12_000) { disconnected(); return }
        // Only a stable recovery resets the retry budget, not a flapping welcome.
        if connected, now - connectedAt >= 10_000 { attempts = 0 }
        defer { reportViewing() }
        guard player.watchManaged, connected, let timeline, let media else { return }
        player.updateRoomStartupPosition(timeline.position(at: serverNow))
        // A recorded catalog source can renew its expiring CDN URL in place. Its
        // durable card identity remains the same while AVPlayerItem changes.
        if acceptedItem !== av.currentItem, let current = av.currentItem, media.kind == "catalog",
           let spec = player.watchSpec, spec.pageURL == media.pageURL,
           spec.folderTitles == media.folderTitles, spec.voiceTitle == media.voiceTitle,
           spec.qualityHeight == media.qualityHeight,
           !(player.localVideoURL != nil && (spec.startTime ?? 0) > 0) {
            acceptedItem = current; alignedBarrier = -1; lastReadiness = nil
            readiness = WatchReadiness(); stallStartedAt = nil
        }
        guard let item = acceptedItem, item === av.currentItem else {
            av.remotePause()
            reportReady(false, buffering: false)
            return
        }
        if item.status == .failed || player.playbackError != nil {
            if !player.isRefreshingSource {
                error = "Источник видео недоступен. Проверьте интернет и откройте карточку или локальный файл заново."
                playbackWarning = true
            }
            if !player.isRefreshingSource, acceptedAt != nil {
                offerOpening = false; offerFulfilled = false
                offerError = "Источник видео недоступен. Проверьте интернет и повторите попытку."
            }
            readiness = WatchReadiness()
            av.remotePause(); reportReady(false, buffering: false); return
        }
        guard item.status == .readyToPlay, !player.isRefreshingSource,
              let duration = player.duration, duration.isFinite, duration > 0 else {
            readiness = WatchReadiness()
            av.remotePause(); reportReady(false, buffering: false); return
        }
        let mismatch = media.kind == "local" ? abs(duration - (media.duration ?? 0)) > 0.5
            : peers.filter { $0.id != participantID }.compactMap(\.duration).contains { abs($0 - duration) > 2 }
        if mismatch {
            error = "Длительности видео не совпадают. Выберите одинаковую версию видео."
            if acceptedAt != nil { offerOpening = false; offerFulfilled = false; offerError = error }
            av.remotePause(); reportReady(false, buffering: false, duration: duration); return
        }
        let end = commonDuration > 0 ? commonDuration : duration
        if !timeline.paused, position >= end - 0.05 {
            av.remotePause()
            if lastEndRevision != timeline.revision {
                lastEndRevision = timeline.revision
                control("pause")
            }
            return
        }
        // Stepped away (player window closed): hold still; the room keeps going without us.
        if away { av.remotePause(); reportReady(false, buffering: false, duration: duration, reason: "away"); return }
        if alignedBarrier != barrier {
            // Into a running room: land ahead of it and start when it arrives (see below).
            align(to: catchUpTarget(timeline), barrier: barrier)
            return
        }
        // A local correction seek inside the buffer keeps the last report: it never pauses the room.
        if let until = localSeekUntil {
            if now < until { return }
            localSeekUntil = nil; readiness = WatchReadiness()
            WatchLog.shared.write("local-seek-timeout", ["position": position])
        }
        let time = serverNow
        let shouldRun = !timeline.paused && time >= timeline.at
        // AVFoundation's own waiting is off in room mode, so a stall is a stall notification, an
        // empty buffer while it should play, or a playhead that stopped advancing.
        if !shouldRun || av.rate == 0 || abs(position - progressPosition) > 0.02 { progressPosition = position; progressAt = now }
        let frozen = shouldRun && av.rate > 0 && now - progressAt > 1_000 && time - timeline.at > 1_000
        var stallSource: String?
        if let at = av.stalledAt, at != handledStall { handledStall = at; stallSource = "notification" }
        else if shouldRun, item.isPlaybackBufferEmpty { stallSource = "buffer-empty" }
        else if frozen { stallSource = "frozen" }
        if let source = stallSource, !stalledLocally {
            stalledLocally = true; readiness = WatchReadiness(); syncError = nil; correcting = false
            WatchLog.shared.write("stall", ["source": source, "position": position, "ahead": bufferedAhead(item)])
            WatchSyncLog.shared.note("⏸ подгрузка видео на \(WatchSyncLog.clock(position))")
        }
        let ranges = loadedRanges(item)
        let ready = readiness.update(playable: !item.isPlaybackBufferEmpty,
                                     position: position, duration: duration, ranges: ranges, now: now,
                                     fast: media.kind == "catalog" && item.accessLog()?.events.last.map {
                                         WatchReadiness.fastNetwork(segmentsDuration: $0.segmentsDownloadedDuration,
                                                                    transferDuration: $0.transferDuration)
                                     } == true)
        if ready {
            stalledLocally = false
            if !firstReady { firstReady = true; offerOpening = false; offerFulfilled = true; offerError = nil; timing("first-ready") }
        }
        let buffering = !ready && stalledLocally && !timeline.paused
        if ready {
            stallStartedAt = nil
            if playbackWarning { error = nil; playbackWarning = false }
        } else if media.kind == "catalog", !timeline.paused || ["waiting", "buffering"].contains(timeline.reason) {
            if stallStartedAt == nil { stallStartedAt = now }
            if now - stallStartedAt! >= 60_000 {
                stallStartedAt = nil
                player.recoverWatchStall()
            }
        }
        reportReady(ready, buffering: buffering, duration: duration, reason: ready ? "ok" : (stalledLocally ? "stall" : "buffer-ahead"), ahead: bufferedAhead(item))
        // The room waits only for connected viewers that are not catching up; we use our own readiness.
        let needed = peers.filter { $0.connected && $0.catchingUp != true && $0.id != participantID }
        guard ready, needed.allSatisfy({ $0.ready && !$0.buffering }) else { av.remotePause(); return }
        guard !applyingRemote else { return }
        // Our own pause/seek is in flight: hold still until the room acknowledges it.
        if let pending = pendingControl {
            if now - pending.at >= Self.pendingControlTimeoutMS { pendingControl = nil }
            else if ["pause", "seek"].contains(pending.action) { av.remotePause(); return }
        }
        guard timeline.paused || clock.hasSample else {
            av.remotePause(); status = "Синхронизация часов…"; return
        }
        if let pending = prerolling, pending.revision == timeline.revision, av.rate == 0 {
            if now - pending.at < 600 { return }
            prerolling = nil   // preroll is taking too long: start the ordinary way below
        }
        if !timeline.paused, time < timeline.at {
            if continuingRevision == timeline.revision, av.rate > 0 { return }
            scheduleStart(at: timeline.at); return
        }
        // A scheduled start (e.g. a catch-up rendezvous) has not begun yet: nothing to correct.
        if let start = hostStartAt {
            if av.rate > 0, !timeline.paused, now < start + 100 { return }
            hostStartAt = nil
        }
        // Catching up to a running room (joined, reconnected, reopened the player): wait just ahead
        // of it and start exactly when it reaches this frame; if it already passed, jump ahead again.
        if !timeline.paused, av.rate == 0 {
            let ahead = position - timeline.position(at: time)
            if ahead > 0.03 {
                if ahead > catchUpLead + 3 { catchUp(timeline); return }
                prerollStart(at: time + ahead / timeline.rate * 1000)
                return
            }
            if -ahead > 0.5, !inBuffer(item, timeline.position(at: time)) {
                catchUpLead = min(15, catchUpLead * 1.5); catchUp(timeline); return
            }
        }
        if timeline.paused { av.remotePause() }
        // Smooth currentTime jitter; a fresh start/seek restarts the estimate.
        let target = timeline.position(at: time)
        let raw = target - position
        let playing = shouldRun && av.rate > 0
        if playing, let previous = syncError, abs(raw - previous) < 0.5 { syncError = previous * 0.6 + raw * 0.4 } else { syncError = raw }
        let correction = timeline.correction(localPosition: target - syncError!, serverTime: time, correcting: correcting)
        // A crossed pause/play or a late start leaves a few hundred ms: jump inside the buffer
        // rather than spending seconds on a rate correction.
        // One jump at most every 3 s, the rest is rate correction: back-to-back seeks only fall further behind.
        if shouldRun, playing, abs(syncError!) > Self.localSeekThreshold, case .rate = correction,
           now - lastLocalSeekAt > 3_000, inBuffer(item, target) {
            localSeek(to: target, error: raw); return
        }
        if playing { av.reanchor() }
        if case .seek(let goal) = correction {
            if shouldRun, inBuffer(item, goal) { localSeek(to: goal, error: raw) }
            else {
                WatchLog.shared.write("correct-seek", ["errorMs": raw * 1000, "local": false, "position": goal])
                WatchSyncLog.shared.note("↷ коррекция прыжком: было \(WatchSyncLog.signed(raw * 1000)) мс → \(WatchSyncLog.clock(goal))")
                if shouldRun { catchUp(timeline) } else { align(to: goal, barrier: barrier) }
            }
            return
        }
        guard shouldRun else { return }
        var rate = timeline.rate, isCorrecting = false
        if case .rate(let value) = correction { rate = value; isCorrecting = true }
        if playing, isCorrecting != correcting {
            correcting = isCorrecting
            WatchLog.shared.write(isCorrecting ? "correct-start" : "correct-end", ["errorMs": syncError! * 1000, "rate": rate])
            WatchSyncLog.shared.note(isCorrecting
                ? "≈ коррекция скоростью \(String(format: "%.3f", rate)): отставание \(WatchSyncLog.signed(syncError! * 1000)) мс"
                : "≈ коррекция закончена: отставание \(WatchSyncLog.signed(syncError! * 1000)) мс")
        }
        if abs(Double(av.rate) - rate) > 0.0001 {
            if !firstStart { firstStart = true; timing("start") }
            av.remoteRate(Float(rate))
        }
        // Sampled on the room clock's grid, so both devices log the same instants (sync.log).
        let slot = (time / 5_000).rounded(.down)
        if playing, slot != lastSample {
            lastSample = slot
            WatchSyncLog.shared.sample(roomMs: slot * 5_000, position: position, errorMs: syncError! * 1000, rate: rate,
                                       ahead: bufferedAhead(item), title: media.title)
            WatchLog.shared.write("sync", ["roomMs": slot * 5_000, "position": position, "errorMs": syncError! * 1000, "rawMs": raw * 1000, "rate": rate,
                                           "ahead": bufferedAhead(item), "offsetMs": clock.offset])
        }
    }

    static let localSeekThreshold = 0.3
    private func loadedRanges(_ item: AVPlayerItem) -> [ClosedRange<Double>] {
        item.loadedTimeRanges.compactMap { value -> ClosedRange<Double>? in
            let range = value.timeRangeValue
            let start = range.start.seconds, end = CMTimeRangeGetEnd(range).seconds
            return start.isFinite && end.isFinite && end >= start ? start...end : nil
        }
    }
    private func bufferedAhead(_ item: AVPlayerItem) -> Double {
        var end = position
        for range in loadedRanges(item).sorted(by: { $0.lowerBound < $1.lowerBound }) where range.lowerBound <= end + 0.05 && range.upperBound >= position {
            end = max(end, range.upperBound)
        }
        return end - position
    }
    /// A correction target is "in buffer" when it and the next half second are already loaded.
    private func inBuffer(_ item: AVPlayerItem, _ target: Double) -> Bool {
        loadedRanges(item).contains { $0.lowerBound <= target + 0.05 && $0.upperBound >= target + 0.5 }
    }
    /// Drift correction inside the buffer: seek while playing, without pausing or touching the room.
    private func localSeek(to target: Double, error raw: Double) {
        // Playback continues while the seek runs, so aim where the room will be when it lands.
        let goal = target + seekLead * (timeline?.rate ?? 1)
        WatchLog.shared.write("correct-seek", ["errorMs": raw * 1000, "local": true, "position": goal, "leadMs": seekLead * 1000])
        WatchSyncLog.shared.note("↷ коррекция прыжком: было \(WatchSyncLog.signed(raw * 1000)) мс → \(WatchSyncLog.clock(goal)) (внутри буфера)")
        localSeekUntil = now + 3_000; syncError = nil; correcting = false; lastLocalSeekAt = now
        let id = applyID, began = now
        player.player.remoteSeek(to: CMTime(seconds: goal, preferredTimescale: 600)) { [weak self] success in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.applyID == id else { return }
                if success { self.seekLead = min(0.5, max(0.05, self.seekLead * 0.6 + (self.now - began) / 1000 * 0.4)) }
                self.localSeekUntil = nil; self.syncError = nil
            }
        }
    }

    /// The guard survives asynchronous seeks; stale completion cannot ready or start a later barrier.
    private func align(to position: Double, barrier targetBarrier: Int) {
        guard !applyingRemote, let item = acceptedItem else { return }
        readiness = WatchReadiness()
        cancelApply()
        applyingRemote = true
        let id = applyID, currentEpoch = epoch
        let revision = timeline?.revision
        let target = commonDuration > 0 ? min(commonDuration, max(0, position)) : max(0, position)
        player.player.remotePause()
        applyTask = Task { [weak self, item] in
            guard let self else { return }
            let success = await withCheckedContinuation { continuation in
                self.player.player.remoteSeek(to: CMTime(seconds: target, preferredTimescale: 600)) { continuation.resume(returning: $0) }
            }
            guard !Task.isCancelled, self.applyID == id, self.epoch == currentEpoch,
                  self.barrier == targetBarrier, self.timeline?.revision == revision,
                  self.player.player.currentItem === item else { return }
            self.applyingRemote = false; self.applyTask = nil
            if success { self.alignedBarrier = targetBarrier; self.tick() }
            else { self.error = "Не удалось перейти к общей позиции."; self.reportReady(false, buffering: false) }
        }
    }

    /// Shared start on the host clock: AVPlayer begins at the room's `at` instant (frame-accurate)
    /// instead of when a timer happens to fire. Falls back to a timer if AVFoundation can't.
    private func scheduleStart(at serverTime: Double) {
        guard !applyingRemote, let timeline, startedRevision != timeline.revision, prerolling?.revision != timeline.revision else { return }
        let av = player.player
        if !av.automaticallyWaitsToMinimizeStalling, av.rate == 0 { prerollStart(at: serverTime); return }
        startWithTimer(at: serverTime)
    }

    /// Decode ahead first, then show the exact room frame at `serverTime`: without the preroll
    /// AVPlayer started on time but stalled ~0.5 s behind the room right after.
    private func prerollStart(at serverTime: Double) {
        guard let timeline, prerolling == nil else { return }
        let av = player.player
        guard !av.automaticallyWaitsToMinimizeStalling else { startWithTimer(at: serverTime); return }
        let revision = timeline.revision
        prerolling = (revision, now, serverTime)
        av.remotePreroll(rate: Float(timeline.rate)) { [weak self] finished in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.startPrerolled(revision: revision, prerolled: finished) }
            }
        }
    }

    /// Lands ahead of the running room; tick() starts playback when the room reaches it.
    private func catchUp(_ timeline: WatchTimeline) {
        let target = catchUpTarget(timeline)
        WatchLog.shared.write("catch-up", ["position": target, "leadMs": catchUpLead * 1000])
        align(to: target, barrier: barrier)
    }
    private func catchUpTarget(_ timeline: WatchTimeline) -> Double {
        timeline.paused ? timeline.position(at: serverNow) : timeline.position(at: serverNow + catchUpLead * 1000)
    }

    private func setAway(_ value: Bool) {
        guard away != value else { return }
        away = value
        WatchLog.shared.write(value ? "away" : "back", ["position": position])
        cancelApply()
        if value { player.player.remotePause() }
        else { alignedBarrier = -1; readiness = WatchReadiness(); lastReadiness = nil }
        tick()
    }

    /// Whether this Mac has the shared video open: a player window (or the mini player) showing
    /// it, or an accepted offer on its way there. A failed offer is not open.
    private func reportViewing() {
        guard connected, media != nil else { return }
        let viewing = player.watchManaged && !away && (openOfferedPlayer == nil || offerOpening)
        if let value = viewingReport.next(viewing: viewing, known: peers.first { $0.id == participantID }?.viewing) {
            WatchLog.shared.write("viewing", ["open": value])
            send(["type": "viewing", "epoch": epoch, "viewing": value])
        }
    }

    private func startPrerolled(revision: Int, prerolled: Bool) {
        guard let pending = prerolling, pending.revision == revision else { return }
        prerolling = nil
        let av = player.player
        guard let timeline, timeline.revision == revision, !timeline.paused, av.rate == 0, player.watchManaged else { return }
        // A late preroll starts a moment from now — still on the frame the room is at then.
        let at = max(pending.target, serverNow + 30)
        let delay = (at - serverNow) / 1000
        let host = CMTimeAdd(CMClockGetTime(CMClockGetHostTimeClock()), CMTime(seconds: max(0, delay), preferredTimescale: 1_000_000_000))
        let frame = timeline.position(at: at)
        if av.remoteStart(rate: Float(timeline.rate), itemTime: frame, atHostTime: host) {
            if !firstStart { firstStart = true; timing("start") }
            startedRevision = revision; syncError = nil; correcting = false
            progressPosition = frame; progressAt = now + delay * 1000; hostStartAt = now + delay * 1000
            WatchLog.shared.write("start", ["inMs": delay * 1000, "position": frame, "mode": "hostTime",
                                            "prerolled": prerolled, "prerollMs": now - pending.at])
        } else { startWithTimer(at: at) }
    }

    private func startWithTimer(at serverTime: Double) {
        guard let timeline else { return }
        let delay = (serverTime - serverNow) / 1000
        player.player.remotePause()
        applyingRemote = true; scheduledStart = true
        let id = applyID, currentEpoch = epoch, currentBarrier = barrier, revision = timeline.revision
        WatchLog.shared.write("start", ["inMs": delay * 1000, "position": position, "mode": "timer"])
        applyTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(max(0, delay * 1000)))
            guard !Task.isCancelled, let self, self.applyID == id, self.epoch == currentEpoch,
                  self.barrier == currentBarrier, self.timeline?.revision == revision else { return }
            self.applyingRemote = false; self.scheduledStart = false; self.applyTask = nil
            if !self.firstStart { self.firstStart = true; self.timing("start") }
            self.startedRevision = revision
            self.player.player.remoteRate(Float(self.timeline?.rate ?? 1))
            self.tick()
        }
    }

    private func cancelApply() {
        applyID = UUID(); applyTask?.cancel(); applyTask = nil; applyingRemote = false; scheduledStart = false; prerolling = nil; hostStartAt = nil
        localSeekUntil = nil
        player.player.currentItem?.cancelPendingSeeks()
    }

    private func reportReady(_ ready: Bool, buffering: Bool, duration: Double? = nil, reason: String = "not-ready", ahead: Double? = nil) {
        guard connected, media != nil else { return }
        let key = "\(epoch):\(barrier):\(ready):\(buffering):\(duration ?? 0)"
        guard key != lastReadiness else { return }
        lastReadiness = key
        var log: [String: Any] = ["ready": ready, "buffering": buffering, "barrier": barrier, "reason": reason, "position": position]
        if let ahead { log["ahead"] = ahead }
        WatchLog.shared.write("ready", log)
        var fields: [String: Any] = ["type": "ready", "epoch": epoch, "barrier": barrier, "ready": ready, "buffering": buffering]
        if let duration { fields["duration"] = duration }
        send(fields)
    }

    func control(_ action: String, value: Double? = nil) {
        guard connected, media != nil, let timeline else { player.player.remotePause(); return }
        if action == "playAtRate", let value {
            let rate = min(2, max(0.5, value))
            if abs(timeline.rate - rate) < 0.001 { control("play") }
            else { playAfterRate = rate; control("rate", value: rate) }
            return
        }
        // A toggle follows our own in-flight intent first, so a quick double press undoes itself.
        if let pending = pendingControl, now - pending.at >= Self.pendingControlTimeoutMS { pendingControl = nil }
        let intendsToPlay = pendingControl.flatMap { ["play", "pause"].contains($0.action) ? $0.action == "play" : nil }
            ?? (!timeline.paused || ["waiting", "buffering"].contains(timeline.reason))
        let action = action == "toggle" ? (intendsToPlay ? "pause" : "play") : action
        guard ["play", "pause", "seek", "rate"].contains(action) else { return }
        guard action == "pause" || canControl else { player.player.remotePause(); return }
        var fields: [String: Any] = ["type": "control", "epoch": epoch, "revision": timeline.revision, "action": action]
        if action == "seek" {
            guard let value, value.isFinite else { return }
            fields["position"] = min(max(0, value), commonDuration > 0 ? commonDuration : value)
        } else if action == "rate" {
            guard let value, value.isFinite else { return }
            fields["rate"] = min(2, max(0.5, value))
        }
        if action == "pause" || action == "seek" { playAfterRate = nil; player.player.remotePause() }
        pendingControl = (action, timeline.revision, now)
        WatchLog.shared.write("control", ["action": action, "revision": timeline.revision])
        send(fields)
    }

    func shareCurrentWhenConnected() {
        if connected { shareCurrent(); return }
        if !startingHost && !isActive { createOnThisMac() }
        Task { [weak self] in
            for _ in 0..<100 {
                guard let self else { return }
                if self.connected { self.shareCurrent(); return }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    func shareCurrent() {
        guard connected else { return }
        sourceTask?.cancel(); error = nil
        let requestGeneration = generation
        let sharedItem = player.player.currentItem
        let title = player.title
        sourceTask = Task { [weak self] in
            guard let self else { return }
            do {
                var descriptor: WatchMedia
                if let spec = self.player.watchSpec {
                    if CollapsEmbed.accepts(spec.pageURL) {
                        throw WatchFailure("Для совместного просмотра Collaps откройте карточку фильма или сериала, а не прямую ссылку на плеер.")
                    }
                    descriptor = WatchMedia(kind: "catalog", title: spec.title, pageURL: try WatchProtocol.pageURL(spec.pageURL),
                                            year: spec.year, folderTitles: spec.folderTitles, voiceTitle: spec.voiceTitle, qualityHeight: spec.qualityHeight, stream: self.player.watchStreamHint)

                } else if let url = self.player.localVideoURL {
                    guard let duration = self.player.duration, duration.isFinite, duration > 0 else { throw WatchFailure("Дождитесь загрузки длительности файла.") }
                    let fingerprint = try await Task.detached(priority: .userInitiated) { try WatchProtocol.fingerprint(url) }.value
                    try Task.checkCancellation()
                    guard self.connected, self.generation == requestGeneration, self.player.player.currentItem === sharedItem else {
                        throw WatchFailure("Видео или соединение сменилось. Повторите отправку текущего видео.")
                    }
                    descriptor = WatchMedia(kind: "local", title: title, duration: duration, fingerprint: fingerprint)
                    self.pendingLocalURL = url
                } else if self.acceptedItem === self.player.player.currentItem, let current = self.media, current.kind == "catalog" {
                    descriptor = current
                } else { throw WatchFailure("Откройте карточку фильма либо одинаковые локальные файлы. Прямые ссылки на поток не передаются.") }
                descriptor = try descriptor.fittingWireBudget()
                let data = try descriptor.encoded()
                let json = try JSONSerialization.jsonObject(with: data)
                if descriptor.kind == "catalog" {
                    // A partial download has a different time origin; resolve the full
                    // catalog stream on the host too before joining the common timeline.
                    let partial = self.player.localVideoURL != nil && (self.player.watchSpec?.startTime ?? 0) > 0
                    self.pendingCatalogItem = partial ? nil : sharedItem
                    self.pendingCatalogResolving = !partial && sharedItem == nil && self.player.isRefreshingSource
                    self.pendingCatalogMedia = descriptor
                }
                let start = self.player.watchStartPosition
                self.player.setWatchManaged(true)
                WatchLog.shared.write("share", ["kind": descriptor.kind, "hint": descriptor.stream != nil])
                self.send(["type": "media", "descriptor": json, "position": start])
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    func dismissOffer() {
        preparation.cancel(); acceptAutostart.cancel()
        offerDismissed = true; offerOpening = false; offerRequestID = UUID()
        sourceTask?.cancel(); sourceTask = nil
        openOfferedPlayer = nil
        let previousPanel = localPanel; localPanel = nil; previousPanel?.cancel(nil)
        if !offerFulfilled, player.watchManaged {
            player.player.remotePause(); player.setWatchManaged(false); acceptedItem = nil
            reportReady(false, buffering: false)
        }
    }

    func acceptOffer(openPlayer: @escaping () -> Void) {
        guard connected, let media else { return }
        acceptAutostart.accept(epoch: epoch)
        acceptedAt = now; firstReady = false; firstStart = false
        openOfferedPlayer = openPlayer
        offerDismissed = false; offerOpening = true; offerError = nil
        WatchLog.shared.write("accept")
        if media.kind == "local" { chooseMatchingFile() }
        else { player.setWatchManaged(true); load(media, allowHint: !hintFallbackUsed) }
    }

    private func timing(_ event: String) {
        guard let acceptedAt else { return }
        WatchLog.shared.write(event, ["msSinceAccept": max(0, now - acceptedAt)])
    }

    private func openedOfferedPlayer() {
        timing("player-open")
        openOfferedPlayer?()
        openOfferedPlayer = nil
    }

    private func prepareOffer(_ descriptor: WatchMedia) -> Task<(StreamItem, Bool), Error> {
        let preparingEpoch = epoch
        return preparation.prepare(key: preparingEpoch) { [weak self, player] in
            try await player.prepareWatchMedia(descriptor) {
                guard let self, self.epoch == preparingEpoch else { return }
                self.expiredHintEpoch = preparingEpoch
                self.player.updatingWatchLink()
            }
        }
    }

    private func autostartAcceptedPlayer() {
        guard let timeline, connected, canControl else { return }
        if acceptAutostart.attached(epoch: epoch, paused: timeline.paused) { control("play") }
    }

    private func load(_ descriptor: WatchMedia, allowHint: Bool = true) {
        let mediaEpoch = epoch
        if descriptor.kind == "local" {
            if let url = pendingLocalURL { pendingLocalURL = nil; verifyLocal(url, descriptor: descriptor, epoch: mediaEpoch) }
            else { status = "Выберите такой же локальный файл" }
            return
        }
        sourceTask?.cancel()
        player.beginWatchOpening(descriptor, position: timeline?.position(at: serverNow) ?? 0, checking: allowHint && expiredHintEpoch != mediaEpoch && descriptor.stream != nil)
        openedOfferedPlayer()
        let request = UUID(); offerRequestID = request
        acceptedItem = nil; lastReadiness = nil; readiness = WatchReadiness()
        if mediaBy != participantID { offerOpening = true; offerError = nil }
        sourceTask = Task { [weak self] in
            guard let self else { return }
            do {
                if !allowHint { self.preparation.cancel() }
                let task = allowHint ? self.prepareOffer(descriptor) : self.preparation.prepare(key: mediaEpoch) { [player = self.player] in
                    try await player.prepareWatchMedia(descriptor, allowHint: false)
                }
                let (source, hinted) = try await task.value
                try Task.checkCancellation()
                guard self.epoch == mediaEpoch, self.offerRequestID == request, self.player.watchManaged else { return }
                self.usingHint = hinted
                self.player.installWatchMedia(source, descriptor: descriptor)
                self.acceptedItem = self.player.player.currentItem
                self.alignedBarrier = -1; self.lastReadiness = nil; self.readiness = WatchReadiness()
                self.autostartAcceptedPlayer()
                self.tick()
            } catch {
                guard !Task.isCancelled, self.epoch == mediaEpoch, self.offerRequestID == request else { return }
                self.offerOpening = false
                self.offerError = "Не удалось открыть видео. Проверьте интернет и повторите попытку."
                self.error = self.offerError
                self.player.showWatchSourceFailure()
                self.reportReady(false, buffering: false)
            }
        }
    }

    func retryMedia() {
        guard let media else { return }
        error = nil; sourceTask?.cancel(); acceptedItem = nil; alignedBarrier = -1; lastReadiness = nil
        player.player.remotePause(); reportReady(false, buffering: false)
        player.setWatchManaged(true)
        if media.kind == "local", let matchedLocalURL { verifyLocal(matchedLocalURL, descriptor: media, epoch: epoch) }
        else { load(media, allowHint: !hintFallbackUsed) }
    }

    func chooseMatchingFile() {
        guard let media, media.kind == "local" else { return }
        if let localPanel { localPanel.makeKeyAndOrderFront(nil); return }
        let panel = NSOpenPanel()
        panel.title = "Выберите такой же файл (файл не отправляется)"
        panel.allowedContentTypes = [.movie, .video]
        panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        localPanel = panel
        let mediaEpoch = epoch
        if !offerFulfilled { acceptAutostart.accept(epoch: epoch) }
        panel.begin { [weak self] result in
            guard let self, self.localPanel === panel else { return }
            self.localPanel = nil
            self.offerOpening = false
            guard result == .OK, let url = panel.url, self.epoch == mediaEpoch, self.isActive else { return }
            self.verifyLocal(url, descriptor: media, epoch: mediaEpoch)
        }
    }

    /// Same checked entry point as the file panel; useful to native automation without bypassing matching.
    func matchLocalFile(_ url: URL) {
        guard isActive, let media, media.kind == "local", url.isFileURL else { return }
        verifyLocal(url, descriptor: media, epoch: epoch)
    }

    private func verifyLocal(_ url: URL, descriptor: WatchMedia, epoch mediaEpoch: Int) {
        sourceTask?.cancel()
        player.setWatchManaged(true); offerOpening = true; offerError = nil
        // The matching file is the room's video: it opens at the room's time.
        player.followRoom()
        if let timeline { player.updateRoomStartupPosition(timeline.position(at: serverNow)) }
        acceptedItem = nil; matchedLocalURL = nil
        alignedBarrier = -1; lastReadiness = nil
        player.player.remotePause(); reportReady(false, buffering: false)
        sourceTask = Task { [weak self] in
            let scope = url.startAccessingSecurityScopedResource()
            defer { if scope { url.stopAccessingSecurityScopedResource() } }
            guard let self else { return }
            do {
                let fingerprint = try await Task.detached(priority: .userInitiated) { try WatchProtocol.fingerprint(url) }.value
                let duration = try await AVURLAsset(url: url).load(.duration).seconds
                try Task.checkCancellation()
                guard self.epoch == mediaEpoch, self.isActive else { return }
                guard fingerprint == descriptor.fingerprint, duration.isFinite,
                      abs(duration - (descriptor.duration ?? 0)) <= 0.5 else { throw WatchFailure("Файлы не совпадают (проверка выборок и длительности). Выберите тот же файл.") }
                self.player.openLocal(url, watchTogether: true, forRoom: true)
                self.matchedLocalURL = url; self.acceptedItem = self.player.player.currentItem
                self.error = nil; self.alignedBarrier = -1; self.lastReadiness = nil
                self.openedOfferedPlayer()
                self.autostartAcceptedPlayer()
                self.tick()
            } catch {
                guard !Task.isCancelled, self.epoch == mediaEpoch else { return }
                self.error = error.localizedDescription; self.offerError = error.localizedDescription; self.offerOpening = false
                self.reportReady(false, buffering: false)
            }
        }
    }

    private func disconnected() {
        guard isActive, connected || socket != nil else { return }
        preparation.cancel(); acceptAutostart.cancel()
        sourceTask?.cancel(); sourceTask = nil; offerRequestID = UUID(); offerOpening = false
        retryTask?.cancel(); retryTask = nil
        clock = WatchClock()
        stopTransport()
        player.player.remotePause(); cancelApply()
        connected = false; lastReadiness = nil; alignedBarrier = -1
        status = "Связь потеряна"
        guard let code, let participantID, let resumeToken, attempts < 5 else {
            let connectionError = URL(string: server)?.host.map(WatchProtocol.isTailscaleHost) == true
                ? "Не удаётся подключиться. Проверьте, что Tailscale включён на обоих компьютерах и вы в одной сети"
                : "Не удалось подключиться к серверу."
            finish(message: code == nil ? connectionError : "Связь потеряна. Повторы исчерпаны; подключитесь заново.")
            return
        }
        attempts += 1
        let delay = min(8.0, pow(2, Double(attempts - 1))) + Double.random(in: 0...0.4)
        status = "Связь потеряна. Повтор \(attempts)/5…"
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.isActive else { return }
            self.openSocket(auth: ["type": "resume", "code": code, "participantId": participantID, "resumeToken": resumeToken])
        }
    }

    private func stopTransport() {
        generation = UUID()
        playerGeneration = UUID()
        player.player.tagRemote(generation: playerGeneration, revision: -1)
        receiveTask?.cancel(); receiveTask = nil
        pingTask?.cancel(); pingTask = nil
        authTask?.cancel(); authTask = nil
        sendTask?.cancel(); sendTask = nil
        socket?.cancel(with: .goingAway, reason: nil); socket = nil
        session?.invalidateAndCancel(); session = nil
    }

    func leave(closeRoom: Bool = false) {
        // Let the final native-client frame reach the embedded host before stopping it,
        // preserving host_left/host_closed rather than racing it with shutdown. The room
        // closes its listener itself; this independent deadline also covers a failed send.
        if connected, socket != nil, let closingHost = roomHost {
            roomHost = nil
            Task {
                try? await Task.sleep(for: .seconds(1))
                closingHost.stop()
            }
        }
        // Flush the explicit leave before closing. No reservation token survives locally.
        if let socket, connected {
            let previous = sendTask, receiver = receiveTask, closingSession = session
            let type = closeRoom && isHost ? "close" : "leave"
            // Detach transport cleanup until the final frame is flushed; finish() still
            // invalidates generation synchronously, so no late frame can revive this room.
            self.socket = nil; session = nil; receiveTask = nil
            Task {
                let deadline = Task {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled else { return }
                    socket.cancel(with: .goingAway, reason: nil)
                    closingSession?.invalidateAndCancel()
                }
                defer { deadline.cancel() }
                await previous?.value
                try? await socket.send(.string("{\"v\":1,\"type\":\"\(type)\"}"))
                receiver?.cancel()
                socket.cancel(with: .normalClosure, reason: nil)
                closingSession?.invalidateAndCancel()
            }
        }
        finish(message: nil)
    }

    private func finish(message: String?) {
        preparation.cancel(); acceptAutostart = WatchAcceptAutostart()
        hostTask?.cancel(); hostTask = nil
        roomHost?.stop(); roomHost = nil; hostedAddress = nil; startingHost = false
        stopTransport()
        retryTask?.cancel(); retryTask = nil
        tickTask?.cancel(); tickTask = nil
        sourceTask?.cancel(); sourceTask = nil
        sleepObservation = nil
        cancelApply(); localPanel?.cancel(nil); localPanel = nil
        if player.watchManaged { player.player.remotePause() }; player.setWatchManaged(false)
        connected = false; isActive = false; isHost = false
        code = nil; participantID = nil; resumeToken = nil; peers = []; media = nil; mediaBy = nil; timeline = nil
        offerRequestID = UUID(); offerOpening = false; offerError = nil; offerDismissed = false; offerFulfilled = false
        acceptedAt = nil; firstReady = false; firstStart = false; usingHint = false; hintFallbackUsed = false; openOfferedPlayer = nil
        acceptedItem = nil; pendingLocalURL = nil; matchedLocalURL = nil
        pendingCatalogItem = nil; pendingCatalogMedia = nil; playAfterRate = nil; pendingCatalogResolving = false
        pendingControl = nil; continuingRevision = nil
        epoch = -1; barrier = -1; alignedBarrier = -1; lastReadiness = nil; lastEndRevision = nil; clock = WatchClock()
        syncError = nil; correcting = false; localSeekUntil = nil; handledStall = nil; stalledLocally = false; startedRevision = nil
        prerolling = nil; lastLocalSeekAt = -Double.infinity; away = false; catchUpLead = 4
        status = message ?? "Вы вышли из комнаты"
        error = message
    }
}

private enum WatchPartnerSecret {
    private static var query: [String: Any] { [kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "Rezkaload") + ".watch.partner", kSecAttrAccount as String: "room"] }
    static func loadOrCreate() throws -> String {
        var read = query; read[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(read as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data, let value = String(data: data, encoding: .utf8) { return try WatchProtocol.roomCode(value) }
        guard status == errSecItemNotFound else { throw WatchFailure("Keychain unavailable") }
        var bytes = [UInt8](repeating: 0, count: 12)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw WatchFailure("Random unavailable") }
        let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
        let value = String(bytes.map { alphabet[Int($0 & 31)] })
        var write = query; write[kSecValueData as String] = Data(value.utf8)
        write[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(write as CFDictionary, nil) == errSecSuccess else { throw WatchFailure("Keychain unavailable") }
        return value
    }
    static func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw WatchFailure("Keychain unavailable") }
    }
}
