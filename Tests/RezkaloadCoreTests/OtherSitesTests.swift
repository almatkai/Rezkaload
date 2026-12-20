import XCTest
@testable import RezkaloadCore

/// Kinogo mirrors, KinoBar and HDrezka clones (go.hdrezka.pro): cards with another
/// player, cards behind a robot check, cards in windows-1251.
final class OtherSitesTests: XCTestCase {
    private let kinogo = URL(string: "https://kz.kinogo.ai/filmy/6962-chelovek-pauk-4-novyj-den.html")!

    private let kinogoCard = """
    <html><head><title>Человек Паук 4: Новый день 2026 смотреть онлайн бесплатно на киного</title>
    <meta property="og:title" content="Человек Паук 4: Новый день 2026 смотреть онлайн бесплатно на киного"></head><body>
    <h1>Человек Паук 4: Новый день (2026)</h1>
    <span style="font-style: italic;">Spider-Man: Brand New Day</span>
    <div class="r-1"><div class="rl-1">Название:</div><div class="rl-3">Spider-Man: Brand New Day</div></div>
    <div class="r-1"><div class="rl-1">Год выпуска:</div><div class="rl-2"><a href="/2026/">2026</a></div></div>
    <iframe src="https://player.example/embed/movie/90039"></iframe></body></html>
    """

    private let cloneCard = """
    <html><head><title>Симпсоны The Simpsons (1989) смотреть онлайн</title>
    <meta property="og:title" content="Симпсоны"></head><body>
    <h1 itemprop="name">Симпсоны 38 сезон 11 серия</h1>
    <div class="pmovie__original-title" itemprop="alternateName">The Simpsons</div>
    <div class="pmovie__year"><span>США</span><span>1989</span><span>22 мин.</span></div>
    <iframe src="https://player.example/embed/movie/358?host=kinogo.cc"></iframe>
    <a href="#"><span id="dle-captcha"><img src="/engine/modules/antibot/antibot.php"></span></a></body></html>
    """

    private func result(_ title: String, _ info: String, _ path: String) -> SearchResult {
        SearchResult(url: URL(string: "https://act.hdrezka.inc/filmy/\(path).html")!, title: title,
                     posterURL: nil, kind: "Фильм", info: info, episodes: "")
    }

    private func playerless(_ html: String, url: URL? = nil) -> PlayerlessPage? {
        do { _ = try CinemarProvider.metadata(html: html, url: url ?? kinogo); return nil }
        catch { return error as? PlayerlessPage }
    }

    func testKinogoCardGivesItsNameYearAndOriginalName() throws {
        let page = try XCTUnwrap(playerless(kinogoCard))
        XCTAssertEqual(page.title, "Человек Паук 4: Новый день")
        XCTAssertEqual(page.year, "2026")
        XCTAssertEqual(page.originalTitle, "Spider-Man: Brand New Day")
        XCTAssertEqual(page.titles, ["Человек Паук 4: Новый день"])
        XCTAssertFalse(page.removed)
    }

    func testCloneCardDropsTheEpisodeFromItsName() throws {
        let page = try XCTUnwrap(playerless(cloneCard, url: URL(string: "https://go.hdrezka.pro/45045-simpsony-simpsons-1989.html")!))
        XCTAssertEqual(page.title, "Симпсоны")
        XCTAssertEqual(page.year, "1989")
        XCTAssertEqual(page.originalTitle, "The Simpsons")
    }

    func testMissingForeignNameIsNotAName() throws {
        let html = """
        <h1>Битва моторов (2026)</h1><div>Год выпуска: <a>2026</a></div>
        <div>Зарубежное название: <span>Отсутствует</span></div><iframe src="https://player.example/embed/movie/1"></iframe>
        """
        let page = try XCTUnwrap(playerless(html))
        XCTAssertEqual(page.title, "Битва моторов")
        XCTAssertEqual(page.originalTitle, "")
    }

    func testCinemarCardShowsItsNameWithoutTheYear() throws {
        let html = "<h1>Битва моторов (2026)</h1><iframe data-src=\"https://cinemar.cc/embed/118774/x\"></iframe>"
        let catalog = try CinemarProvider.metadata(html: html, url: kinogo)
        XCTAssertEqual(catalog.title, "Битва моторов")
        XCTAssertEqual(catalog.year, "2026")
    }

    func testCardNameCleanup() {
        XCTAssertEqual(CinemarProvider.cardName("Айда! 1 сезон 7 серия"), "Айда!")
        XCTAssertEqual(CinemarProvider.cardName("Человек Паук 4: Новый день 2026 смотреть онлайн бесплатно"), "Человек Паук 4: Новый день")
        XCTAssertEqual(CinemarProvider.cardName("Клан Сопрано (1999-2007)"), "Клан Сопрано")
        XCTAssertEqual(CinemarProvider.cardName("1917"), "1917")
    }

    func testCloseNameWithTheSameYearMatchesOnlyWhenItIsTheOnlyOne() {
        let results = [
            result("Человек-паук: Новый день", "2026, фантастика", "116338-novyy-den"),
            result("Человек-паук: Вдали от дома", "2019, фантастика", "40809-vdali"),
        ]
        XCTAssertEqual(CinemarProvider.similarMedia(title: "Человек Паук 4: Новый день", year: "2026", in: results)?
            .url.lastPathComponent, "116338-novyy-den.html")
        XCTAssertNil(CinemarProvider.similarMedia(title: "Человек Паук 4: Новый день", year: "2025", in: results))
        XCTAssertNil(CinemarProvider.similarMedia(title: "Человек Паук 4: Новый день", year: "", in: results))
        // A one-word name is too vague to be a part of another.
        XCTAssertNil(CinemarProvider.similarMedia(title: "Симпсоны", year: "2007", in: [result("Симпсоны в кино", "2007, мультфильм", "2104")]))
        let twins = results + [result("Новый день: Человек-паук", "2026, драма", "1")]
        XCTAssertNil(CinemarProvider.similarMedia(title: "Человек Паук 4: Новый день", year: "2026", in: twins))
    }

    func testRobotChecksAreToldFromPages() {
        XCTAssertTrue(BotCheck.isCheck("<title>Just a moment...</title><script>window._cf_chl_opt = {}</script>", status: 403))
        XCTAssertTrue(BotCheck.isCheck("<div id=content>Loading...</div><script src=\"/antibot/static/peel.js\"></script>", status: 404))
        XCTAssertTrue(BotCheck.isCheck("<h1 jstcache=\"0\"></h1><div>ERR_NAME_NOT_RESOLVED</div>", status: 404))
        // DLE's comment captcha lives under /engine/modules/antibot/ on ordinary pages.
        XCTAssertFalse(BotCheck.isCheck(cloneCard, status: 200))
        XCTAssertFalse(BotCheck.isCheck(cloneCard, status: 404))
        XCTAssertFalse(BotCheck.isCheck("<h1>Страница не найдена</h1>", status: 404))
    }

    func testWindows1251PageIsDecoded() throws {
        let html = "<html><head><meta http-equiv=\"Content-Type\" content=\"text/html; charset=windows-1251\"></head><h1>Мстители: Доктор Дум (2026)</h1></html>"
        let data = try XCTUnwrap(html.data(using: .windowsCP1251))
        XCTAssertTrue(HTTPDocument(data: data, url: kinogo).text.contains("Мстители: Доктор Дум"))
        let named = try XCTUnwrap("<h1>Мстители</h1>".data(using: .windowsCP1251))
        XCTAssertTrue(HTTPDocument(data: named, url: kinogo, charset: "windows-1251").text.contains("Мстители"))
        XCTAssertEqual(HTTPDocument(data: Data("<h1>Дюна</h1>".utf8), url: kinogo).text, "<h1>Дюна</h1>")
    }
}

// MARK: - The whole lookup over a stub web

private final class StubWeb: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var pages: [(prefix: String, status: Int, body: String)] = []
    nonisolated(unsafe) static var requested: [String] = []
    private static let lock = NSLock()

    static func serve(_ pages: [(String, Int, String)]) {
        lock.withLock { self.pages = pages.map { (prefix: $0.0, status: $0.1, body: $0.2) }; requested = [] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let page = Self.lock.withLock { () -> (prefix: String, status: Int, body: String)? in
            Self.requested.append(url.absoluteString)
            return Self.pages.first { url.absoluteString.hasPrefix($0.prefix) }
        }
        let status = page?.status ?? 404
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                                              headerFields: ["Content-Type": "text/html"])!,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data((page?.body ?? "not found").utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

extension OtherSitesTests {
    private func fixture(_ name: String) throws -> String {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures"))
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func provider(browser: CinemarProvider.Browser? = nil) -> CinemarProvider {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubWeb.self]
        return CinemarProvider(http: HTTPClient(session: URLSession(configuration: config)), mirrors: MirrorCache(), browser: browser)
    }

    private func searchCard(_ title: String, _ info: String, _ url: String) -> String {
        """
        <div class="postItem" data-id="1"><div class="postItem-title">
        <h2 class="postTitle"><a href="\(url)">\(title)</a></h2><span class="misc">\(info)</span></div></div>
        """
    }

    private var site: URL { URL(string: "https://act.hdrezka.inc")! }
    private var found: String { "https://act.hdrezka.inc/filmy/117839-shepot-za-oknom.html" }
    private var challenge: String { "<title>Just a moment...</title><script>window._cf_chl_opt = {cType: 'managed'}</script>" }

    /// A card behind a robot check goes through the browser; its other name and the
    /// original name find the film, checked against the found card's original name.
    func testCardBehindARobotCheckIsFoundByItsOriginalName() async throws {
        let card = """
        <h1>Шёпот (2026)</h1><div itemprop="alternateName">The Whisper Man</div>
        <iframe src="https://api.datavex.ws/embed/movie/1"></iframe>
        """
        StubWeb.serve([
            (kinogo.absoluteString, 403, challenge),
            ("https://act.hdrezka.inc/search/", 200, searchCard("Шёпот за окном", "2026, триллер", found)),
            (found, 200, try fixture("movie-page.html")),
            ("https://cinemar.cc/", 200, try fixture("movie-embed.html")),
        ])
        let opened = OpenedPages()
        let catalog = try await provider(browser: { url in
            await opened.add(url)
            return HTTPDocument(data: Data(card.utf8), url: url)
        }).catalog(at: kinogo, fallbackSite: site)
        XCTAssertEqual(catalog.pageURL.absoluteString, found)
        XCTAssertEqual(catalog.foundFor, kinogo)
        let browsed = await opened.urls
        XCTAssertEqual(browsed, [kinogo])
        XCTAssertTrue(StubWeb.requested.contains { $0.contains("q=The%20Whisper%20Man") })
    }

    func testAnotherFilmUnderTheOriginalNameIsNotTaken() async throws {
        let card = """
        <h1>Шёпот (2026)</h1><div itemprop="alternateName">Whispers</div>
        <iframe src="https://api.datavex.ws/embed/movie/1"></iframe>
        """
        StubWeb.serve([
            (kinogo.absoluteString, 200, card),
            ("https://act.hdrezka.inc/search/", 200, searchCard("Шёпот за окном", "2026, триллер", found)),
            (found, 200, try fixture("movie-page.html")),
            ("https://cinemar.cc/", 200, try fixture("movie-embed.html")),
        ])
        do {
            _ = try await provider().catalog(at: kinogo, fallbackSite: site)
            XCTFail("another film was taken")
        } catch let missing as PlayerlessPage {
            XCTAssertEqual(missing.elsewhere, .notFound("act.hdrezka.inc"))
        }
    }

    func testWithoutABrowserTheRobotCheckIsNamed() async throws {
        StubWeb.serve([(kinogo.absoluteString, 404, "<div>Loading...</div><script src=\"/antibot/static/peel.js\"></script>")])
        do {
            _ = try await provider().catalog(at: kinogo, fallbackSite: site)
            XCTFail("the check page was read as a card")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Сайт kz.kinogo.ai проверяет, что вы не робот, и не пускает приложение.")
        }
    }
}

private actor OpenedPages {
    var urls: [URL] = []
    func add(_ url: URL) { urls.append(url) }
}
