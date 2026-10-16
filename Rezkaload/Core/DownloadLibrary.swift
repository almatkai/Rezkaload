import Foundation

/// A presentation-only projection: never changes queue order or persisted history.
enum DownloadLibrary {
    enum Section: String, CaseIterable, Identifiable {
        case unwatched, transfers, attention, online, watched
        var id: Self { self }
        var title: String {
            switch self {
            case .unwatched: return "Скачано · не просмотрено"
            case .transfers: return "Загрузки и очередь"
            case .attention: return "Требуют внимания"
            case .online: return "Онлайн"
            case .watched: return "Просмотрено"
            }
        }
        var initiallyExpanded: Bool { self != .transfers && self != .watched }
    }

    enum Filter: String, CaseIterable, Identifiable {
        case all, unwatched, transfers, watched
        var id: Self { self }
        var title: String {
            switch self {
            case .all: return "Все"
            case .unwatched: return "Не просмотрено"
            case .transfers: return "В процессе"
            case .watched: return "Просмотрено"
            }
        }
        func includes(_ section: Section) -> Bool {
            switch self {
            case .all: return true
            case .unwatched: return section == .unwatched || section == .online
            case .transfers: return section == .transfers || section == .attention
            case .watched: return section == .watched
            }
        }
    }

    struct Group: Identifiable {
        let id: String
        let title: String?
        var items: [DownloadItem]
    }

    static func section(for item: DownloadItem) -> Section {
        // An old watched flag must not hide an active re-download or an error.
        if item.status != .downloading && item.status != .streamed,
           item.recovery != nil || (item.status.isActive && item.spec == nil) { return .attention }
        switch item.status {
        case .queued, .downloading, .paused: return .transfers
        case .failed, .cancelled: return .attention
        case .completed:
            guard item.filePath != nil, item.recovery != .restartRequired,
                  item.recovery != .unavailable else { return .attention }
            return item.watched == true ? .watched : .unwatched
        case .streamed: return item.watched == true ? .watched : .online
        }
    }

    static func groups(in section: Section, items: [DownloadItem]) -> [Group] {
        let ordered = items.filter { self.section(for: $0) == section }.sorted {
            if section == .transfers, $0.queuePosition != $1.queuePosition {
                return ($0.queuePosition ?? .greatestFiniteMagnitude) < ($1.queuePosition ?? .greatestFiniteMagnitude)
            }
            if $0.downloadedDate != $1.downloadedDate { return $0.downloadedDate > $1.downloadedDate }
            return $0.id.uuidString < $1.id.uuidString
        }
        var result: [Group] = []
        var indices: [String: Int] = [:]
        for item in ordered {
            let identity = seriesIdentity(item)
            let key = identity?.key ?? "item:\(item.id)"
            if let index = indices[key] {
                result[index].items.append(item)
            } else {
                indices[key] = result.count
                result.append(Group(id: key, title: identity?.title, items: [item]))
            }
        }
        // Keep the real queue order in transfers; library episodes read naturally.
        if section != .transfers {
            for index in result.indices where result[index].title != nil {
                result[index].items.sort {
                    let left = $0.spec?.folderTitles.joined(separator: " / ") ?? $0.movieName
                    let right = $1.spec?.folderTitles.joined(separator: " / ") ?? $1.movieName
                    let comparison = left.localizedStandardCompare(right)
                    if comparison != .orderedSame { return comparison == .orderedAscending }
                    if $0.movieName != $1.movieName { return $0.movieName.localizedStandardCompare($1.movieName) == .orderedAscending }
                    return $0.id.uuidString < $1.id.uuidString
                }
            }
        }
        return result
    }

    private static func seriesIdentity(_ item: DownloadItem) -> (key: String, title: String)? {
        guard let spec = item.spec, !spec.folderTitles.isEmpty else { return nil }
        var page = URLComponents(url: spec.pageURL, resolvingAgainstBaseURL: false)
        page?.query = nil
        page?.fragment = nil
        let title = spec.title + (spec.year.isEmpty ? "" : " (\(spec.year))")
        return ("series:" + (page?.string ?? spec.pageURL.absoluteString), title)
    }
}
