import XCTest
@testable import RezkaloadCore

final class MirrorTests: XCTestCase {
    func testNetworkClassification() {
        for code: URLError.Code in [.secureConnectionFailed, .timedOut, .cannotConnectToHost,
                                    .cannotFindHost, .dnsLookupFailed, .networkConnectionLost,
                                    .serverCertificateUntrusted] {
            XCTAssertTrue(CinemarProvider.isMirrorNetworkError(URLError(code)))
        }
        XCTAssertFalse(CinemarProvider.isMirrorNetworkError(URLError(.cancelled)))
        XCTAssertFalse(CinemarProvider.isMirrorNetworkError(URLError(.notConnectedToInternet)))
        XCTAssertFalse(CinemarProvider.isMirrorNetworkError(HTTPStatusFailure(code: 404)))
    }

    func testCacheIsolationAndRemoval() async {
        let first = MirrorCache()
        let second = MirrorCache()
        await first.set("act.hdrezka.inc", for: "lv.hdrezka.inc")
        let remembered = await first.host(for: "lv.hdrezka.inc")
        let isolated = await second.host(for: "lv.hdrezka.inc")
        XCTAssertEqual(remembered, "act.hdrezka.inc")
        XCTAssertNil(isolated)
        await first.set(nil, for: "lv.hdrezka.inc")
        let removed = await first.host(for: "lv.hdrezka.inc")
        XCTAssertNil(removed)
    }

    func testPersistentCacheSurvivesRelaunch() async {
        let suite = "Rezkaload-MirrorTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        await MirrorCache(defaults: defaults).set("act.hdrezka.inc", for: "lv.hdrezka.inc")
        let relaunched = MirrorCache(defaults: defaults)
        let restored = await relaunched.host(for: "lv.hdrezka.inc")
        XCTAssertEqual(restored, "act.hdrezka.inc")
        await relaunched.set(nil, for: "lv.hdrezka.inc")
        let forgotten = await MirrorCache(defaults: defaults).host(for: "lv.hdrezka.inc")
        XCTAssertNil(forgotten)
        await relaunched.set("lv.hdrezka.inc", for: "lv.hdrezka.inc")
        let selfMapped = await relaunched.host(for: "lv.hdrezka.inc")
        XCTAssertNil(selfMapped)
    }

    func testPageTimeoutDoesNotChangeDefaultRequest() {
        let http = HTTPClient()
        let url = URL(string: "https://hdrezka.inc/movie?q=1")!
        XCTAssertEqual(http.request(url, timeout: 15).timeoutInterval, 15)
        XCTAssertEqual(http.request(url).timeoutInterval, URLRequest(url: url).timeoutInterval)
    }
}

private final class MirrorProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        if url.host == "lv.hdrezka.inc" || url.path == "/fail" || url.host == "hdrezka.inc" && url.path == "/root" {
            client?.urlProtocol(self, didFailWithError: URLError(.secureConnectionFailed))
        } else if url.path == "/404" {
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("missing".utf8))
            client?.urlProtocolDidFinishLoading(self)
        } else {
            var final = URLComponents(url: url, resolvingAgainstBaseURL: false)!
            final.host = "act.hdrezka.inc"
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: final.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("<iframe src='https://cinemar.cc/embed/1'></iframe>".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}

extension MirrorTests {
    private func provider() -> CinemarProvider {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MirrorProtocol.self]
        return CinemarProvider(http: HTTPClient(session: URLSession(configuration: config)), mirrors: MirrorCache())
    }

    func testFallbackPreservesPathAndQueryAndRemembersFinalHost() async throws {
        let provider = provider()
        let url = URL(string: "https://lv.hdrezka.inc/movie?q=1")!
        let page = try await provider.pageDocument(url)
        XCTAssertEqual(page.url.absoluteString, "https://act.hdrezka.inc/movie?q=1")
        let host = await provider.mirrors.host(for: "lv.hdrezka.inc")
        XCTAssertEqual(host, "act.hdrezka.inc")
        let repeated = try await provider.pageDocument(url)
        XCTAssertEqual(repeated.url, page.url)
    }

    func testBothHostsFailWithHelpfulError() async {
        do {
            _ = try await provider().pageDocument(URL(string: "https://lv.hdrezka.inc/fail")!)
            XCTFail("Expected failure")
        } catch {
            XCTAssertTrue(error is MediaFailure)
            XCTAssertTrue(error.localizedDescription.contains("заблокирован"))
        }
    }

    func testHTTPFailureDoesNotFallback() async {
        do {
            _ = try await provider().pageDocument(URL(string: "https://other.hdrezka.inc/404")!)
            XCTFail("Expected failure")
        } catch {
            XCTAssertEqual((error as? HTTPStatusFailure)?.code, 404)
        }
    }

    func testTwoLabelHostDoesNotFallback() async {
        do {
            _ = try await provider().pageDocument(URL(string: "https://hdrezka.inc/root")!)
            XCTFail("Expected failure")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .secureConnectionFailed)
        }
    }
}
