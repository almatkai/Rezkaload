import Foundation

/// An update must not turn a user's paused/failed/stopped jobs into active jobs.
/// Only jobs that were active when installation began are queued for relaunch.
struct UpdateRestartPlan {
    let resumeIDs: Set<UUID>

    init(items: [DownloadItem]) {
        resumeIDs = Set(items.filter { $0.spec != nil && [.queued, .downloading].contains($0.status) }.map(\.id))
    }

    func restored(_ item: DownloadItem) -> DownloadItem {
        guard resumeIDs.contains(item.id), item.status == .paused else { return item }
        var result = item
        result.status = .queued
        result.stage = nil
        result.speed = nil
        result.remainingSeconds = nil
        return result
    }
}
