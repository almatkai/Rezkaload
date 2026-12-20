import XCTest
@testable import RezkaloadCore

/// Cards from HDrezka look-alikes (ag.hdrezka-best.site) carry the description but no
/// player: a banner says the right holder had the video removed.
final class PlayerlessPageTests: XCTestCase {
    private let page = URL(string: "https://ag.hdrezka-best.site/films/1-fantasy/65-garri-potter-i-filosofskiy-kamen-2001.html")!

    private let removedCard = """
    <h1>Гарри Поттер и философский камень (2001)</h1>
    <div class="foriginal">Harry Potter and the Sorcerers Stone</div>
    <iframe width="700" height="400" data-src="https://www.youtube.com/embed/xbZikQXM6QY?autoplay=1"></iframe>
    <div class="fsubtext">Плеер также доступен на телефоне и планшете.</div>
    <div><center><img itemprop="image" title="Заблокировано по просьбе правообладателя" src="/templates/rezka/images/block.png" alt="Заблокировано по просьбе правообладателя"><center></div>
    """

    private func result(_ title: String, _ info: String, _ path: String) -> SearchResult {
        SearchResult(url: URL(string: "https://act.hdrezka.inc/filmy/\(path).html")!, title: title,
                     posterURL: nil, kind: "Фильм", info: info, episodes: "")
    }

    func testRemovedCardNamesTheFilmWithoutTheYearInTheTitle() {
        XCTAssertThrowsError(try CinemarProvider.metadata(html: removedCard, url: page)) { error in
            XCTAssertEqual(error as? PlayerlessPage,
                           PlayerlessPage(title: "Гарри Поттер и философский камень", year: "2001", removed: true))
        }
    }

    func testCardWithoutPlayerOrBannerIsNotCalledRemoved() {
        XCTAssertThrowsError(try CinemarProvider.metadata(html: "<h1>Film</h1><iframe src='https://cinemar.cc.evil.test/a'></iframe>", url: page)) { error in
            XCTAssertEqual(error as? PlayerlessPage, PlayerlessPage(title: "Film", year: "", removed: false))
        }
    }

    func testSameTitleAndYearPicksTheFilmAmongSequelsAndTheSeries() {
        let results = [
            result("Гарри Поттер и Тайная комната", "2002, фэнтези, приключения", "16242-tajnaja-komnata"),
            result("Гарри Поттер и философский камень", "2026, фэнтези, драма", "116426-serial"),
            result("Гарри Поттер и философский камень", "2001, семейный, приключения, фэнтези", "23114-filosofskij-kamen"),
        ]
        let match = CinemarProvider.sameMedia(title: "Гарри Поттер и философский камень", year: "2001", in: results)
        XCTAssertEqual(match?.url.lastPathComponent, "23114-filosofskij-kamen.html")
    }

    func testTitlesMatchAcrossCaseYoAndPunctuation() {
        let results = [result("Ёлки — 2", "2011, комедия", "elki-2")]
        XCTAssertNotNil(CinemarProvider.sameMedia(title: "елки 2", year: "2011", in: results))
    }

    func testLoneTitleOneYearOffStillMatchesButAnotherFilmDoesNot() {
        let results = [result("Дюна", "2021, фантастика", "dune"), result("Дюна", "1984, фантастика", "dune-1984")]
        XCTAssertEqual(CinemarProvider.sameMedia(title: "Дюна", year: "2020", in: results)?.url.lastPathComponent, "dune.html")
        XCTAssertNil(CinemarProvider.sameMedia(title: "Дюна", year: "2000", in: results))
        XCTAssertNil(CinemarProvider.sameMedia(title: "Дюна: Часть вторая", year: "2024", in: results))
    }

    func testWithoutAYearOnlyAnUnambiguousTitleMatches() {
        let one = [result("Дюна", "2021, фантастика", "dune")]
        XCTAssertNotNil(CinemarProvider.sameMedia(title: "Дюна", year: "", in: one))
        let two = one + [result("Дюна", "1984, фантастика", "dune-1984")]
        XCTAssertNil(CinemarProvider.sameMedia(title: "Дюна", year: "", in: two))
    }

    func testEachNameOfADoubleTitleIsLookedUp() {
        XCTAssertEqual(PlayerlessPage(title: "Чикаго в огне / Пожарные Чикаго", year: "2012", removed: true).titles,
                       ["Чикаго в огне", "Пожарные Чикаго"])
        XCTAssertEqual(PlayerlessPage(title: "Дюна", year: "2021", removed: true).titles, ["Дюна"])
    }

    func testMessageSaysWhereTheFilmWasLookedForAndWhatWasThere() {
        let missing = PlayerlessPage(title: "Гарри Поттер и философский камень", year: "2001", removed: true)
        XCTAssertEqual(missing.lookedUp(.notFound("act.hdrezka.inc")).errorDescription,
                       "Сайт убрал это видео по просьбе правообладателя. На act.hdrezka.inc «Гарри Поттер и философский камень» (2001) тоже не нашёлся. Попробуйте найти его по названию.")
        XCTAssertEqual(missing.lookedUp(.alsoWithoutPlayer("act.hdrezka.inc")).errorDescription,
                       "Сайт убрал это видео по просьбе правообладателя. На act.hdrezka.inc «Гарри Поттер и философский камень» (2001) есть, но тоже без видео: смотреть его сейчас негде.")
    }
}
