import XCTest
@testable import RezkaloadCore

final class UpdateTests: XCTestCase {
    private func item(_ status: DownloadItem.DownloadStatus) -> DownloadItem {
        let spec = DownloadSpec(pageURL: URL(string: "https://example.com/movie")!, title: "Movie", year: "2026",
                                folderTitles: [], voiceTitle: nil, qualityHeight: 720)
        var item = DownloadItem(spec: spec, directoryURL: FileManager.default.temporaryDirectory, position: 3)
        item.status = status
        item.resume = ResumeState(fingerprint: "2-test", segmentsDone: 1, bytesDone: 376)
        item.progress = 50
        return item
    }

    func testUpdateResumesOnlyPreviouslyActiveJobs() {
        let running = item(.downloading), queued = item(.queued), paused = item(.paused)
        let failed = item(.failed), cancelled = item(.cancelled)
        let plan = UpdateRestartPlan(items: [running, queued, paused, failed, cancelled])
        XCTAssertEqual(plan.resumeIDs, Set([running.id, queued.id]))
        var drained = running
        drained.status = .paused
        drained.stage = "Closing writer"
        drained.speed = 100
        drained.remainingSeconds = 3
        let restored = plan.restored(drained)
        XCTAssertEqual(restored.status, .queued)
        XCTAssertEqual(restored.resume, running.resume)
        XCTAssertEqual(restored.progress, 50)
        XCTAssertEqual(restored.queuePosition, 3)
        XCTAssertNil(restored.stage)
        XCTAssertNil(restored.speed)
        XCTAssertEqual(plan.restored(paused).status, .paused)
        XCTAssertEqual(plan.restored(failed).status, .failed)
        XCTAssertEqual(plan.restored(cancelled).status, .cancelled)
    }

    func testCompletedWhilePreparingIsNotDownloadedAgain() {
        var running = item(.downloading)
        let plan = UpdateRestartPlan(items: [running])
        running.status = .completed
        running.filePath = URL(fileURLWithPath: "/tmp/finished.mp4")
        XCTAssertEqual(plan.restored(running).status, .completed)
        XCTAssertEqual(plan.restored(running).filePath, running.filePath)
    }

    func testLegacyRecordWithoutSpecIsNotQueued() {
        var legacy = item(.downloading)
        legacy.spec = nil
        let plan = UpdateRestartPlan(items: [legacy])
        XCTAssertTrue(plan.resumeIDs.isEmpty)
        legacy.status = .paused
        XCTAssertEqual(plan.restored(legacy).status, .paused)
    }
}
