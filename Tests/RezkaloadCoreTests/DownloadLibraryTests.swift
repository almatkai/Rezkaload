import XCTest
@testable import RezkaloadCore

final class DownloadLibraryTests: XCTestCase {
    private func item(_ status: DownloadItem.DownloadStatus = .completed, title: String = "Сериал",
                      page: String = "https://example.com/series/1.html", folders: [String] = [],
                      position: Double = 0) -> DownloadItem {
        let spec = DownloadSpec(pageURL: URL(string: page)!, title: title, year: "2026",
                                folderTitles: folders, voiceTitle: "Озвучка", qualityHeight: 1080)
        var item = DownloadItem(spec: spec, directoryURL: FileManager.default.temporaryDirectory, position: position)
        item.status = status
        if status == .completed { item.filePath = URL(fileURLWithPath: "/tmp/video.mp4") }
        return item
    }

    func testSectionOrderAndInitialVisibility() {
        XCTAssertEqual(DownloadLibrary.Section.allCases.first, .unwatched)
        XCTAssertEqual(DownloadLibrary.Section.allCases.last, .watched)
        XCTAssertTrue(DownloadLibrary.Section.unwatched.initiallyExpanded)
        XCTAssertFalse(DownloadLibrary.Section.transfers.initiallyExpanded)
        XCTAssertFalse(DownloadLibrary.Section.watched.initiallyExpanded)
        XCTAssertTrue(DownloadLibrary.Section.attention.initiallyExpanded)
    }

    func testClassificationKeepsTransfersAndFailuresOutOfWatchedArchive() {
        for status in [DownloadItem.DownloadStatus.queued, .downloading, .paused] {
            var value = item(status)
            value.watched = true
            XCTAssertEqual(DownloadLibrary.section(for: value), .transfers)
        }
        for status in [DownloadItem.DownloadStatus.failed, .cancelled] {
            var value = item(status)
            value.watched = true
            XCTAssertEqual(DownloadLibrary.section(for: value), .attention)
        }
        var value = item()
        XCTAssertEqual(DownloadLibrary.section(for: value), .unwatched)
        value.watched = true
        XCTAssertEqual(DownloadLibrary.section(for: value), .watched)
        value.filePath = nil
        XCTAssertEqual(DownloadLibrary.section(for: value), .attention)
        value = item(.streamed)
        XCTAssertEqual(DownloadLibrary.section(for: value), .online)
        value.watched = true
        XCTAssertEqual(DownloadLibrary.section(for: value), .watched)
    }

    func testDeletedFilesAndLegacyRecordsRemainAccessible() {
        var missing = item()
        missing.recovery = .restartRequired
        XCTAssertEqual(DownloadLibrary.section(for: missing), .attention)
        missing.recovery = .unavailable
        XCTAssertEqual(DownloadLibrary.section(for: missing), .attention)
        var interrupted = item(.paused)
        interrupted.recovery = .restartRequired
        XCTAssertEqual(DownloadLibrary.section(for: interrupted), .attention)
        interrupted.recovery = nil
        interrupted.spec = nil
        XCTAssertEqual(DownloadLibrary.section(for: interrupted), .attention)
        var legacy = item()
        legacy.spec = nil
        XCTAssertEqual(DownloadLibrary.section(for: legacy), .unwatched)
        XCTAssertNil(DownloadLibrary.groups(in: .unwatched, items: [legacy]).first?.title)
    }

    func testFiltersIncludeAttentionAndOnlineWithoutMixingWatched() {
        for section in DownloadLibrary.Section.allCases {
            XCTAssertTrue(DownloadLibrary.Filter.all.includes(section))
            XCTAssertEqual(DownloadLibrary.Filter.watched.includes(section), section == .watched)
        }
        XCTAssertTrue(DownloadLibrary.Filter.transfers.includes(.attention))
        XCTAssertTrue(DownloadLibrary.Filter.transfers.includes(.transfers))
        XCTAssertFalse(DownloadLibrary.Filter.transfers.includes(.unwatched))
        XCTAssertTrue(DownloadLibrary.Filter.unwatched.includes(.online))
        XCTAssertTrue(DownloadLibrary.Filter.unwatched.includes(.unwatched))
        XCTAssertFalse(DownloadLibrary.Filter.unwatched.includes(.watched))
    }

    func testSeriesGroupAcrossSeasonsVoicesAndQueryStringsInNaturalEpisodeOrder() {
        let episode10 = item(folders: ["Сезон 2", "Серия 10"])
        var episode2 = item(page: "https://example.com/series/1.html?voice=2#player", folders: ["Сезон 2", "Серия 2"])
        episode2.spec?.voiceTitle = "Другая озвучка"
        episode2.spec?.qualityHeight = 720
        let season1 = item(folders: ["Сезон 1", "Серия 12"])
        let season10 = item(folders: ["Сезон 10", "Серия 1"])
        let items = [episode10, season10, episode2, season1]
        let groups = DownloadLibrary.groups(in: .unwatched, items: items)
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups.first?.title, "Сериал (2026)")
        XCTAssertEqual(groups.first?.items.map(\.id), [season1.id, episode2.id, episode10.id, season10.id])
        XCTAssertEqual(items.map(\.id), [episode10.id, season10.id, episode2.id, season1.id], "Projection must not mutate the queue")
    }

    func testFilmsAndDifferentSeriesPagesAreNotMergedByTitle() {
        let film1 = item()
        let film2 = item()
        let series1 = item(folders: ["Серия 1"])
        let series2 = item(page: "https://example.com/series/2.html", folders: ["Серия 2"])
        let groups = DownloadLibrary.groups(in: .unwatched, items: [film1, film2, series1, series2])
        XCTAssertEqual(groups.count, 4)
        XCTAssertEqual(groups.filter { $0.title == nil }.count, 2)
    }

    func testWatchedEpisodesAreSeparatedFromUnwatchedOfSameSeries() {
        let first = item(folders: ["Серия 1"])
        var second = item(folders: ["Серия 2"])
        second.watched = true
        let active = item(.downloading, folders: ["Серия 3"])
        let items = [first, second, active]
        XCTAssertEqual(DownloadLibrary.groups(in: .unwatched, items: items).flatMap(\.items).map(\.id), [first.id])
        XCTAssertEqual(DownloadLibrary.groups(in: .watched, items: items).flatMap(\.items).map(\.id), [second.id])
        XCTAssertEqual(DownloadLibrary.groups(in: .transfers, items: items).flatMap(\.items).map(\.id), [active.id])
    }

    func testTransferGroupsRespectQueuePriorityRatherThanEpisodeNumber() {
        let episode1 = item(.queued, folders: ["Серия 1"], position: 3)
        let episode2 = item(.downloading, folders: ["Серия 2"], position: 1)
        let groups = DownloadLibrary.groups(in: .transfers, items: [episode1, episode2])
        XCTAssertEqual(groups.first?.items.map(\.id), [episode2.id, episode1.id])
    }

    func testNewestFilmIsFirstAndGroupingDoesNotChangeSelectionOrStatus() {
        var older = item()
        older.downloadedDate = Date(timeIntervalSince1970: 1)
        older.isSelected = true
        var newer = item()
        newer.downloadedDate = Date(timeIntervalSince1970: 2)
        let groups = DownloadLibrary.groups(in: .unwatched, items: [older, newer])
        XCTAssertEqual(groups.map(\.id), ["item:\(newer.id)", "item:\(older.id)"])
        XCTAssertTrue(groups[1].items[0].isSelected)
        XCTAssertEqual(groups[1].items[0].status, .completed)
    }
}
