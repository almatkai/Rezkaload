import Darwin
import Foundation
import Network

/// getifaddrs is deliberately restricted to an UP utun IPv4 in Tailscale's CGNAT range.
/// A LAN address or a wildcard can never be selected by the production constructor.
enum TailscaleAddress {
    static func current() -> String? { all().sorted().first }
    static func all() -> Set<String> {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var result = Set<String>()
        var item: UnsafeMutablePointer<ifaddrs>? = first
        while let pointer = item {
            defer { item = pointer.pointee.ifa_next }
            let entry = pointer.pointee
            guard String(cString: entry.ifa_name).hasPrefix("utun"), entry.ifa_flags & UInt32(IFF_UP) != 0,
                  let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let value = String(cString: host)
            if WatchProtocol.isTailscaleHost(value) { result.insert(value) }
        }
        return result
    }
}

/// A bounded native transport adapter; all mutable state is confined to queue.
/// The creator uses the exact same WebSocket protocol/client as the remote participant.
public final class WatchHost: @unchecked Sendable {
    private final class Socket {
        let connection: NWConnection
        var pendingBytes = 0
        var closing = false
        var alive = true
        var pingSentAt: Double?
        var closeDeadline: Double?
        init(_ connection: NWConnection) { self.connection = connection }
    }
    private let queue = DispatchQueue(label: "Rezkaload.watch-host")
    private let clock: () -> Double
    private let testAddress: String?
    private let requestedPort: UInt16?
    private let addresses: () -> Set<String>
    private let bufferedBytes: (Int) -> Int
    private let monitorsAddress: Bool
    private let ownerLoopback: Bool
    // Bounded self-lease lets closed/close frames flush even if the controller releases
    // its last reference on leave. tick() releases it after sockets drain (1s deadline
    // plus at most one 250ms maintenance tick).
    private var drainingLease: WatchHost?
    private var boundAddress: String?
    private var listener: NWListener?
    private var ownerListener: NWListener?
    private var timer: DispatchSourceTimer?
    private var sockets: [UUID: Socket] = [:]
    private var room: WatchRoom!
    public private(set) var ownerCredentials: [String: String]?
    /// Where this Mac's own client connects, set before start() returns. macOS does not
    /// complete a TCP handshake from this Mac to a Network.framework listener bound to its
    /// own Tailscale address (the SYN-ACK goes into the tunnel), so the creator uses a
    /// second, loopback-only listener into the same room. Partners still use start()'s URL.
    public private(set) var ownerURL: URL?
    private var startCompletion: ((Result<URL, Error>) -> Void)?
    private var stopped = false
    private var started = false
    private var lastHeartbeat = 0.0
    /// Retries of the default port while a just-stopped room still holds it. Partners keep the
    /// invitation's port, so moving to 47632 after a quick restart strands them on a dead address.
    private var defaultPortRetries = 0
    /// Called on the host serial queue, without payloads, codes or tokens.
    public var onFailure: ((String) -> Void)?

    public convenience init() { self.init(persistentCode: nil) }
    public convenience init(persistentCode: String?, hostName: String = "Host") {
        var configuration = WatchRoom.Configuration()
        configuration.persistentCode = persistentCode
        self.init(address: nil, port: nil, addresses: TailscaleAddress.all, roomConfiguration: configuration, hostName: hostName)
    }
    /// Explicit SPI for local integration harnesses, never called by app code.
    @_spi(Testing) public convenience init(loopbackPort: UInt16 = 0, simulateBackpressure: Bool = false) {
        self.init(address: "127.0.0.1", port: loopbackPort, addresses: TailscaleAddress.all,
                  bufferedBytes: { simulateBackpressure ? 65536 : $0 })
    }
    init(address: String?, port: UInt16?, addresses: @escaping () -> Set<String>, bufferedBytes: @escaping (Int) -> Int = { $0 }, roomConfiguration: WatchRoom.Configuration = .init(), monitorAddress: Bool? = nil, ownerLoopback: Bool? = nil, hostName: String = "Host") {
        precondition(address == nil || address == "127.0.0.1")
        testAddress = address; requestedPort = port; self.addresses = addresses; self.bufferedBytes = bufferedBytes
        monitorsAddress = monitorAddress ?? (address == nil)
        self.ownerLoopback = ownerLoopback ?? (address == nil)
        let wall = Date().timeIntervalSince1970 * 1000, mono = ProcessInfo.processInfo.systemUptime
        clock = { wall + (ProcessInfo.processInfo.systemUptime - mono) * 1000 }
        room = WatchRoom(now: clock, configuration: roomConfiguration)
        ownerCredentials = room.reservePersistentHost(name: hostName) as? [String: String]
        room.send = { [weak self] id, value in self?.send(id, value) }
        room.requestPing = { [weak self] id in self?.ping(id) }
        room.closeSocket = { [weak self] id, code in self?.close(id, code: code) }
        room.didClose = { [weak self] _ in
            // Closing a hosted room ends admission immediately, then drains the close frames.
            guard let self else { return }
            self.stopOnQueue()
        }
    }
    deinit {
        timer?.cancel(); listener?.cancel(); ownerListener?.cancel()
        for socket in sockets.values { socket.connection.cancel() }
    }
    public func start() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                guard !self.started, !self.stopped else { continuation.resume(throwing: WatchFailure("Хост уже остановлен или запущен.")); return }
                self.started = true
                guard let address = self.testAddress ?? self.addresses().sorted().first else {
                    self.stopped = true; continuation.resume(throwing: WatchFailure("Включите Tailscale на этом Mac")); return
                }
                // Defense in depth against future address discovery changes.
                guard address == self.testAddress || (IPv4Address(address) != nil && WatchProtocol.isTailscaleHost(address)) else {
                    self.stopped = true; continuation.resume(throwing: WatchFailure("Включите Tailscale на этом Mac")); return
                }
                self.boundAddress = address
                self.startCompletion = { continuation.resume(with: $0) }
                self.listen(port: self.requestedPort ?? 47631)
            }
        }
    }
    private func listen(port: UInt16) {
        guard !stopped, let address = boundAddress else { return }
        do {
            // Specify the port only in requiredLocalEndpoint. Passing a nonzero `on:`
            // as well makes Network.framework reject the duplicate bind with EINVAL.
            let listener = try NWListener(using: parameters(address: address, port: port))
            self.listener = listener
            listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener, self.listener === listener, !self.stopped else { return }
                switch state {
                case .ready:
                    guard let actualPort = listener.port?.rawValue, let url = URL(string: "ws://\(address):\(actualPort)/ws") else {
                        self.fail("Не удалось определить порт комнаты."); return
                    }
                    self.lastHeartbeat = self.clock(); self.startTimer()
                    WatchLog.shared.write("host-listen", ["port": Int(actualPort), "retries": self.defaultPortRetries])
                    if self.ownerLoopback { self.listenForOwner(publicURL: url) }
                    else { self.completeStart(publicURL: url, ownerURL: url) }
                case .waiting(let error), .failed(let error):
                    listener.cancel()
                    if self.startCompletion != nil, self.requestedPort == nil, port < 47640,
                       case .posix(let code) = error, code == .EADDRINUSE { self.portBusy(port) }
                    else {
                        WatchLog.shared.write("host-listen-failed", ["port": Int(port), "error": String("\(error)".replacingOccurrences(of: ":", with: " ").prefix(64)), "starting": self.startCompletion != nil])
                        self.fail(self.startCompletion != nil ? "Не удалось открыть порт комнаты (47631–47640)." : "Хост комнаты остановлен. Проверьте Tailscale.")
                    }
                default: break
                }
            }
            listener.start(queue: queue)
        } catch {
            if requestedPort == nil, port < 47640,
               let error = error as? NWError, case .posix(let code) = error, code == .EADDRINUSE { portBusy(port) }
            else {
                WatchLog.shared.write("host-listen-failed", ["port": Int(port), "error": String("\(error)".replacingOccurrences(of: ":", with: " ").prefix(64)), "starting": true])
                fail("Не удалось открыть порт комнаты (47631–47640).")
            }
        }
    }
    /// The default port gets ~3 s to be released by a previous room before falling back.
    private func portBusy(_ port: UInt16) {
        WatchLog.shared.write("host-port-busy", ["port": Int(port), "retries": defaultPortRetries])
        if port == 47631, defaultPortRetries < 12 {
            defaultPortRetries += 1
            queue.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self] in self?.listen(port: port) }
        } else { listen(port: port + 1) }
    }
    private func parameters(address: String, port: UInt16) -> NWParameters {
        let websocket = NWProtocolWebSocket.Options()
        websocket.autoReplyPing = true
        websocket.maximumMessageSize = WatchProtocol.maximumPayload
        websocket.setClientRequestHandler(queue) { _, headers in
            .init(status: headers.contains { $0.name.caseInsensitiveCompare("Origin") == .orderedSame } ? .reject : .accept, subprotocol: nil)
        }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(address), port: NWEndpoint.Port(rawValue: port)!)
        // NW's WebSocket upgrade callback exposes headers, not the request target.
        // Inspect the bounded HTTP request line below WebSocket before passing bytes on.
        parameters.defaultProtocolStack.applicationProtocols = [websocket, NWProtocolFramer.Options(definition: WatchUpgradeGuard.definition)]
        return parameters
    }
    /// Loopback-only entrance for this Mac's own client (see ownerURL). It shares the room,
    /// the Origin/path guards and the credentials checks with the Tailscale listener.
    private func listenForOwner(publicURL: URL) {
        guard !stopped else { return }
        guard let listener = try? NWListener(using: parameters(address: "127.0.0.1", port: 0)) else {
            completeStart(publicURL: publicURL, ownerURL: publicURL); return
        }
        ownerListener = listener
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, self.ownerListener === listener, !self.stopped else { return }
            switch state {
            case .ready:
                let local = listener.port.flatMap { URL(string: "ws://127.0.0.1:\($0.rawValue)/ws") } ?? publicURL
                self.completeStart(publicURL: publicURL, ownerURL: local)
            case .waiting, .failed:
                listener.cancel(); self.ownerListener = nil
                // Before start() returns, fall back to the Tailscale address; afterwards the
                // creator can no longer reach its own room, so close it like a lost listener.
                if self.startCompletion != nil { self.completeStart(publicURL: publicURL, ownerURL: publicURL) }
                else { self.fail("Хост комнаты остановлен. Проверьте Tailscale.") }
            default: break
            }
        }
        listener.start(queue: queue)
    }
    private func completeStart(publicURL: URL, ownerURL: URL) {
        guard let completion = startCompletion else { return }
        startCompletion = nil; self.ownerURL = ownerURL
        completion(.success(publicURL))
    }
    private func startTimer() {
        guard timer == nil else { return }
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
        source.setEventHandler { [weak self] in self?.tick() }; timer = source; source.resume()
    }
    private func tick() {
        if !stopped, monitorsAddress, let boundAddress, !addresses().contains(boundAddress) {
            fail("Адрес Tailscale исчез. Комната закрыта. Включите Tailscale на этом Mac."); return
        }
        if !stopped { room.tick() }
        let time = clock()
        for (id, socket) in sockets where socket.closeDeadline.map({ time >= $0 }) == true { remove(id) }
        if stopped {
            if sockets.isEmpty { timer?.cancel(); timer = nil; drainingLease = nil }
            return
        }
        if time - lastHeartbeat >= 15000 {
            lastHeartbeat = time
            for (id, socket) in sockets where !socket.closing {
                if !socket.alive {
                    // A just-authenticated peer may have been pinged immediately before this
                    // global heartbeat. Give that ping a full heartbeat interval to return.
                    if time - (socket.pingSentAt ?? -Double.infinity) >= 15000 { remove(id) }
                    continue
                }
                ping(id)
            }
        }
    }
    private func ping(_ id: UUID) {
        guard let socket = sockets[id], !socket.closing else { return }
        socket.alive = false
        let sentAt = clock()
        socket.pingSentAt = sentAt
        let metadata = NWProtocolWebSocket.Metadata(opcode: .ping)
        metadata.setPongHandler(queue) { [weak self, weak socket] error in
            guard let self, let socket, self.sockets[id] === socket else { return }
            if error == nil {
                socket.alive = true
                self.room.measuredRTT(id, milliseconds: max(0, self.clock() - sentAt))
            } else { self.remove(id) }
        }
        socket.connection.send(content: nil, contentContext: .init(identifier: "heartbeat", metadata: [metadata]), isComplete: true,
                               completion: .contentProcessed { [weak self] error in if error != nil { self?.remove(id) } })
    }
    private func accept(_ connection: NWConnection) {
        guard !stopped, sockets.count < 400 else { connection.cancel(); return }
        let id = UUID(); sockets[id] = Socket(connection)
        guard room.connected(id) else { remove(id); return }
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready: self.receive(id)
            case .failed, .cancelled: self.remove(id)
            default: break
            }
        }
        connection.start(queue: queue)
    }
    private func receive(_ id: UUID) {
        guard let socket = sockets[id], !socket.closing else { return }
        socket.connection.receiveMessage { [weak self] data, context, complete, error in
            guard let self, let socket = self.sockets[id], !socket.closing else { return }
            if error != nil { self.remove(id); return }
            guard let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata else { self.remove(id); return }
            switch metadata.opcode {
            case .close: self.close(id, code: 1000)
            case .text, .binary:
                if !complete { self.close(id, code: 1009); return }
                self.room.receive(id, data: data ?? Data(), binary: metadata.opcode == .binary)
            case .pong: socket.alive = true
            case .ping: break // autoReplyPing is enabled in the protocol stack.
            default: self.close(id, code: 1002)
            }
            self.receive(id)
        }
    }
    private func send(_ id: UUID, _ value: [String: Any]) {
        guard let socket = sockets[id], !socket.closing,
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes]) else { return }
        guard bufferedBytes(socket.pendingBytes) + data.count <= 65536 else { close(id, code: 1013); return }
        socket.pendingBytes += data.count
        socket.connection.send(content: data, contentContext: .init(identifier: "watch", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)]), isComplete: true, completion: .contentProcessed { [weak self, weak socket] error in
            socket?.pendingBytes -= data.count
            if error != nil { self?.remove(id) }
        })
    }
    private func close(_ id: UUID, code: UInt16) {
        guard let socket = sockets[id], !socket.closing else { return }
        socket.closing = true; socket.closeDeadline = clock() + 1000
        // Immediately revoke transport readiness, even while a slow close is draining.
        room.disconnected(id)
        let metadata = NWProtocolWebSocket.Metadata(opcode: .close)
        // Network's Defined enum predates registered code 1013. With no status
        // metadata, provide the RFC 6455 close payload explicitly (big-endian code).
        metadata.closeCode = code == 1013 ? .protocolCode(.noStatusReceived) : ((try? .init(rawValue: code)) ?? .protocolCode(.normalClosure))
        let closePayload = code == 1013 ? Data([0x03, 0xf5]) : nil
        socket.connection.send(content: closePayload, contentContext: .init(identifier: "close", metadata: [metadata]), isComplete: true, completion: .contentProcessed { [weak self] _ in self?.remove(id) })
    }
    private func remove(_ id: UUID) {
        guard let socket = sockets.removeValue(forKey: id) else { return }
        socket.connection.stateUpdateHandler = nil; socket.connection.cancel(); room.disconnected(id)
    }
    private func fail(_ message: String) {
        WatchLog.shared.write("host-failed", ["message": String(message.replacingOccurrences(of: ":", with: " ").prefix(64)), "starting": startCompletion != nil])
        let completion = startCompletion; startCompletion = nil
        completion?(.failure(WatchFailure(message))); onFailure?(message); stopOnQueue()
    }
    public func stop() { queue.async { self.stopOnQueue() } }
    private func stopOnQueue() {
        guard !stopped else { return }
        stopped = true; drainingLease = self; listener?.cancel(); listener = nil
        ownerListener?.cancel(); ownerListener = nil
        let completion = startCompletion; startCompletion = nil
        completion?(.failure(WatchFailure("Хост комнаты остановлен.")))
        room.shutdown()
        // Even a malicious peer cannot keep a socket/listener alive after leave/quit.
        if sockets.isEmpty { timer?.cancel(); timer = nil; drainingLease = nil }
        else { startTimer() }
    }
}

/// A transparent stream framer below WebSocket. It only gates the HTTP upgrade line;
/// after acceptance both directions pass through without buffering WebSocket frames.
private final class WatchUpgradeGuard: NWProtocolFramerImplementation {
    static let label = "Rezkaload watch upgrade guard"
    static let definition = NWProtocolFramer.Definition(implementation: WatchUpgradeGuard.self)
    required init(framer: NWProtocolFramer.Instance) {}
    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult { framer.passThroughOutput(); return .ready }
    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        var count = 0, valid: Bool?
        _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { bytes, complete in
            guard let bytes else { return 0 }
            count = bytes.count
            let data = Data(bytes)
            if let end = data.range(of: Data("\r\n".utf8)) {
                valid = String(data: data[..<end.lowerBound], encoding: .utf8) == "GET /ws HTTP/1.1"
            } else if count >= 16 * 1024 || complete { valid = false }
            return 0
        }
        if let valid {
            if valid {
                _ = framer.deliverInputNoCopy(length: count, message: .init(instance: framer), isComplete: false)
                framer.passThroughInput()
            } else { framer.markFailed(error: .posix(.EPROTO)) }
            return 0
        }
        return count + 1
    }
    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool) { try? framer.writeOutputNoCopy(length: messageLength) }
    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}
}
