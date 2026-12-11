import XCTest
import Foundation
import Network
import Darwin
@_spi(Testing) @testable import RezkaloadCore

final class WatchHostTests: XCTestCase {
    private final class Client: @unchecked Sendable {
        let socket: URLSessionWebSocketTask
        let session: URLSession
        init(_ url: URL, origin: String? = nil) {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpCookieStorage = nil; configuration.urlCache = nil
            session = URLSession(configuration: configuration)
            var request = URLRequest(url: url)
            if let origin { request.setValue(origin, forHTTPHeaderField: "Origin") }
            socket = session.webSocketTask(with: request); socket.resume()
        }
        deinit { socket.cancel(with: .goingAway, reason: nil); session.invalidateAndCancel() }
        func send(_ type: String, _ fields: [String: Any] = [:]) async throws {
            var value = fields; value["v"] = 1; value["type"] = type
            let bytes = try JSONSerialization.data(withJSONObject: value)
            try await socket.send(.string(String(data: bytes, encoding: .utf8)!))
        }
        func next(_ type: String, matching: @escaping ([String: Any]) -> Bool = { _ in true }) async throws -> [String: Any] {
            for _ in 0..<100 {
                let bytes = try await withThrowingTaskGroup(of: Data.self) { group in
                    group.addTask {
                        switch try await self.socket.receive() {
                        case .data(let value): return value
                        case .string(let value): return Data(value.utf8)
                        @unknown default: throw WatchFailure("Unknown frame")
                        }
                    }
                    group.addTask {
                        try await Task.sleep(for: .seconds(4))
                        self.socket.cancel(with: .goingAway, reason: nil)
                        throw WatchFailure("Timeout waiting for host frame")
                    }
                    defer { group.cancelAll() }
                    return try await group.next()!
                }
                let value = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                if value["type"] as? String == type, matching(value) { return value }
            }
            throw WatchFailure("No matching frame")
        }
    }
    func testRealNativeWebSocketCreateJoinPingAndClose() async throws {
        let host = WatchHost(loopbackPort: 0); defer { host.stop() }
        let url = try await host.start()
        XCTAssertEqual(url.host, "127.0.0.1"); XCTAssertGreaterThan(url.port ?? 0, 0)
        let a = Client(url), b = Client(url)
        try await a.send("create", ["name": "Mac"])
        let welcome = try await a.next("welcome")
        try await b.send("join", ["name": "Windows", "code": welcome["code"]!])
        let joined = try await b.next("welcome")
        XCTAssertEqual((joined["peers"] as? [Any])?.count, 2)
        XCTAssertEqual(joined["barrier"] as? Int, 2)
        try await a.send("ping", ["t0": 42.25]); let pong = try await a.next("pong")
        XCTAssertEqual(pong["t0"] as? Double, 42.25)
        XCTAssertEqual(try XCTUnwrap(pong["serverTime"] as? Double), Date().timeIntervalSince1970 * 1000, accuracy: 1000)
        let transportPong = expectation(description: "Native host replies to transport ping")
        a.socket.sendPing { error in XCTAssertNil(error); transportPong.fulfill() }
        // Keep Foundation's receive pump active while waiting for its transport callback.
        try await a.send("ping", ["t0": 43]); _ = try await a.next("pong")
        await fulfillment(of: [transportPong], timeout: 4)
        try await a.send("close")
        let closed = try await b.next("closed"); XCTAssertEqual(closed["reason"] as? String, "host_closed")
    }
    func testOriginAndNonWSPathAreRejected() async throws {
        let host = WatchHost(loopbackPort: 0); defer { host.stop() }
        let url = try await host.start()
        let values: [(URL, String?)] = [(url, "https://example.test"), (url.deletingLastPathComponent().appendingPathComponent("other"), nil), (URL(string: url.absoluteString + "?token=x")!, nil)]
        for (url, origin) in values {
            let client = Client(url, origin: origin)
            do { try await client.send("create", ["name": "Rejected"]); _ = try await client.next("welcome"); XCTFail("Upgrade accepted") }
            catch { /* The protocol stack rejects the HTTP upgrade before authentication. */ }
        }
        let native = Client(url); try await native.send("create", ["name": "Native"])
        _ = try await native.next("welcome")
    }
    func testOversizedPayloadAndBurstRateLimit() async throws {
        let host = WatchHost(loopbackPort: 0); defer { host.stop() }
        let url = try await host.start()
        let oversized = Client(url)
        try await oversized.socket.send(.string(String(repeating: "x", count: 16385)))
        do { _ = try await oversized.next("error"); XCTFail("Oversized payload accepted") } catch {}
        let rate = Client(url)
        for i in 0..<21 { try await rate.send("ping", ["t0": i]) }
        let error = try await rate.next("error")
        XCTAssertEqual(error["code"] as? String, "rate_limited")
    }
    func testAuthenticationDeadlineAndBackpressureCutoff() async throws {
        var configuration = WatchRoom.Configuration(); configuration.authTimeoutMS = 50
        let auth = WatchHost(address: "127.0.0.1", port: 0, addresses: { [] }, roomConfiguration: configuration)
        defer { auth.stop() }
        let authURL = try await auth.start(), client = Client(authURL)
        try await client.send("ping", ["t0": 1]); _ = try await client.next("pong")
        do { _ = try await client.next("welcome"); XCTFail("Unauthenticated client survived deadline") } catch {}
        XCTAssertEqual(client.socket.closeCode.rawValue, 1008)
        // The kernel absorbs loopback sends. Inject exactly the queued-byte boundary,
        // retaining the real WebSocket transport and close frame, like the Node test.
        let slow = WatchHost(address: "127.0.0.1", port: 0, addresses: { [] }, bufferedBytes: { _ in 65536 })
        defer { slow.stop() }
        let slowURL = try await slow.start(), consumer = Client(slowURL)
        try await consumer.send("ping", ["t0": 1])
        do { _ = try await consumer.next("pong"); XCTFail("Backpressure cutoff ignored") } catch {}
        // Foundation's CloseCode enum omits registered 1013 and reports 1005 on this
        // SDK. scripts/watch-host-interop.mjs asserts the actual wire close is 1013.
        XCTAssertTrue([1005, 1013].contains(consumer.socket.closeCode.rawValue))
    }
    func testRequiredLocalEndpointSupportsNonzeroOSAllocatedPort() async throws {
        // Reserve an ephemeral loopback port, release it, then exercise the same
        // nonzero requiredLocalEndpoint binding that production uses (no `on:`).
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { raw -> Int32 in
                guard Darwin.bind(descriptor, raw, length) == 0 else { return -1 }
                return getsockname(descriptor, raw, &length)
            }
        }
        Darwin.close(descriptor); XCTAssertEqual(result, 0)
        let port = UInt16(bigEndian: address.sin_port)
        let host = WatchHost(loopbackPort: port); defer { host.stop() }
        let url = try await host.start(); XCTAssertEqual(url.port, Int(port))
        let client = Client(url); try await client.send("ping", ["t0": 1]); _ = try await client.next("pong")
    }
    func testOwnerEntersOwnRoomThroughSeparateLoopbackListener() async throws {
        // Production binds partners to the Tailscale address and the creator to loopback;
        // here both listeners are loopback so the shared room can be checked end to end.
        var configuration = WatchRoom.Configuration(); configuration.persistentCode = "ABCDEFGHJKMN"
        let host = WatchHost(address: "127.0.0.1", port: 0, addresses: { ["127.0.0.1"] }, roomConfiguration: configuration,
                             monitorAddress: false, ownerLoopback: true, hostName: "Mac")
        let url = try await host.start()
        let ownerURL = try XCTUnwrap(host.ownerURL)
        XCTAssertEqual(ownerURL.host, "127.0.0.1"); XCTAssertEqual(ownerURL.path, "/ws")
        XCTAssertNotEqual(ownerURL.port, url.port)
        let owner = Client(ownerURL), guest = Client(url)
        try await owner.send(try XCTUnwrap(host.ownerCredentials?["type"]), try XCTUnwrap(host.ownerCredentials).filter { $0.key != "type" })
        let welcome = try await owner.next("welcome")
        XCTAssertEqual(welcome["isHost"] as? Bool, true)
        try await guest.send("join", ["name": "Windows", "code": welcome["code"]!])
        let joined = try await guest.next("welcome")
        XCTAssertEqual((joined["peers"] as? [Any])?.count, 2)
        // The loopback entrance closes with the room.
        host.stop()
        _ = try await guest.next("closed")
        let late = Client(ownerURL)
        do { try await late.send("ping", ["t0": 1]); _ = try await late.next("pong"); XCTFail("Loopback listener outlived the room") }
        catch {}
    }
    func testProductionOwnerReachesRoomOnRealTailnet() async throws {
        // Opt-in: needs Tailscale up on this Mac. REZKALOAD_TAILSCALE_TEST=1 swift test --filter ...
        try XCTSkipUnless(ProcessInfo.processInfo.environment["REZKALOAD_TAILSCALE_TEST"] == "1", "Set REZKALOAD_TAILSCALE_TEST=1")
        let host = WatchHost(persistentCode: "ABCDEFGHJKMN", hostName: "Mac"); defer { host.stop() }
        let url = try await host.start()
        XCTAssertTrue(WatchProtocol.isTailscaleHost(try XCTUnwrap(url.host)))
        let ownerURL = try XCTUnwrap(host.ownerURL); XCTAssertEqual(ownerURL.host, "127.0.0.1")
        let owner = Client(ownerURL), credentials = try XCTUnwrap(host.ownerCredentials)
        try await owner.send(credentials["type"]!, credentials.filter { $0.key != "type" })
        let welcome = try await owner.next("welcome")
        XCTAssertEqual(welcome["isHost"] as? Bool, true)
    }
    func testLoopbackTestHostUsesOneListenerForOwner() async throws {
        let host = WatchHost(loopbackPort: 0); defer { host.stop() }
        let url = try await host.start()
        XCTAssertEqual(host.ownerURL, url)
    }
    func testStopBeforeStartAndMissingTailnetNeverListen() async throws {
        let missing = WatchHost(address: nil, port: nil, addresses: { [] })
        do { _ = try await missing.start(); XCTFail("Missing tailnet accepted") }
        catch { XCTAssertEqual(error.localizedDescription, "Включите Tailscale на этом Mac") }
        let stopped = WatchHost(loopbackPort: 0); stopped.stop()
        do { _ = try await stopped.start(); XCTFail("Stopped host started") } catch {}
    }
    func testAddressDisappearanceClosesRoomWithoutChangingInterfaces() async throws {
        final class Discovery: @unchecked Sendable {
            let lock = NSLock()
            private var values: Set<String> = ["127.0.0.1"]
            func read() -> Set<String> { lock.lock(); defer { lock.unlock() }; return values }
            func disappear() { lock.lock(); values = []; lock.unlock() }
        }
        let discovery = Discovery()
        let host = WatchHost(address: "127.0.0.1", port: 0, addresses: discovery.read, monitorAddress: true)
        defer { host.stop() }
        let failed = expectation(description: "Host reports missing Tailscale address")
        host.onFailure = { message in XCTAssertTrue(message.contains("Адрес Tailscale исчез")); failed.fulfill() }
        let url = try await host.start(), client = Client(url)
        try await client.send("create", ["name": "Mac"]); _ = try await client.next("welcome")
        discovery.disappear()
        let closed = try await client.next("closed"); XCTAssertEqual(closed["reason"] as? String, "shutdown")
        await fulfillment(of: [failed], timeout: 2)
        do { _ = try await host.start(); XCTFail("Host restarted after address loss") } catch {}
    }
    func testShutdownSendsClosedAndCannotRestart() async throws {
        let host = WatchHost(loopbackPort: 0)
        let url = try await host.start(); let client = Client(url)
        try await client.send("create", ["name": "Mac"]); _ = try await client.next("welcome")
        host.stop(); host.stop()
        let closed = try await client.next("closed"); XCTAssertEqual(closed["reason"] as? String, "shutdown")
        do { _ = try await host.start(); XCTFail("Stopped host restarted") } catch {}
    }
}
