import SwiftUI

/// Downloads as a sidebar list (wide window) or inline below the card.
struct DownloadsList: View {
    @ObservedObject var downloadVM: DownloadViewModel
    let player: PlayerViewModel
    let sidebar: Bool
    @State private var deletion: Deletion?

    private struct Deletion {
        let items: [DownloadItem]
        let removeRecord: Bool
        var title: String { items.count > 1 ? "Удалить выбранные загрузки (\(items.count))?" : "Удалить загрузку?" }
    }

    private var orderedItems: [DownloadItem] {
        downloadVM.downloadHistory.sorted {
            if $0.status.isActive != $1.status.isActive { return $0.status.isActive }
            if $0.status.isActive { return ($0.queuePosition ?? 0) < ($1.queuePosition ?? 0) }
            return $0.downloadedDate > $1.downloadedDate
        }
    }

    private var allSelected: Bool {
        let available = downloadVM.downloadHistory.filter { !downloadVM.removingIDs.contains($0.id) }
        return !available.isEmpty && available.allSatisfy(\.isSelected)
    }

    var body: some View {
        Group {
            if sidebar {
                VStack(alignment: .leading, spacing: 0) {
                    // macOS sidebar section headers are non-interactive: keep
                    // queue and bulk-action buttons outside the List header.
                    VStack(alignment: .leading, spacing: 10) { header; selectionControls }
                        .padding(.horizontal, 16).padding(.top, 18).padding(.bottom, 8)
                    List { rows }.listStyle(.sidebar)
                }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    header
                    selectionControls
                    LazyVStack(spacing: 8) { rows }
                }
            }
        }
        .confirmationDialog(deletion?.title ?? "Удалить загрузку?",
                            isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
                            titleVisibility: .visible, presenting: deletion) { pending in
            if pending.removeRecord {
                Button("Удалить записи и видео", role: .destructive) {
                    downloadVM.removeItems(pending.items, deleteData: true)
                }
                if pending.items.contains(where: { $0.status == .completed && $0.filePath != nil }) {
                    Button("Удалить записи, оставить готовые видео", role: .destructive) {
                        downloadVM.removeItems(pending.items, deleteData: false)
                    }
                }
            } else {
                Button("Удалить файл видео", role: .destructive) {
                    for item in pending.items { downloadVM.deleteFile(item) }
                }
            }
            Button("Отмена", role: .cancel) {}
        } message: { pending in
            Text(pending.removeRecord
                 ? "Незавершённые загрузки остановятся, их части и временные файлы будут удалены. Готовые видео и субтитры можно переместить в Корзину или оставить на диске."
                 : "Видео и субтитры будут перемещены в Корзину. Запись останется — видео можно скачать снова.")
        }
    }

    private var selectionControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button(allSelected ? "Снять выбор" : "Выбрать все") { downloadVM.selectAll(!allSelected) }
                    .disabled(downloadVM.downloadHistory.isEmpty)
                Spacer()
                if !downloadVM.selectedItems.isEmpty {
                    Text("Выбрано: \(downloadVM.selectedItems.count)").monospacedDigit().foregroundStyle(.secondary)
                }
            }
            if !downloadVM.selectedItems.isEmpty {
                HStack(spacing: 12) {
                    Menu {
                        Button("Отметить как просмотренные") { downloadVM.markSelectionWatched(true) }
                        Button("Снять отметку «Просмотрено»") { downloadVM.markSelectionWatched(false) }
                    } label: { Label("Просмотрено", systemImage: "checkmark.circle") }
                        .disabled(downloadVM.watchableSelection.isEmpty)
                    Spacer()
                    Button(role: .destructive) {
                        deletion = Deletion(items: downloadVM.selectedItems, removeRecord: true)
                    } label: { Label("Удалить выбранные…", systemImage: "trash") }
                }
            }
        }
        .font(.caption).buttonStyle(.borderless)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("Загрузки").font(.headline).foregroundStyle(.primary)
            Spacer()
            if downloadVM.hasActive {
                Button { downloadVM.pauseAll() } label: { Image(systemName: "pause.fill") }.help("Приостановить все")
            }
            if downloadVM.hasPaused {
                Button { downloadVM.resumeAll() } label: { Image(systemName: "arrow.down.to.line") }.help("Продолжить все загрузки")
            }
            Menu {
                Button("Очистить историю") { downloadVM.clearHistory() }
                    .disabled(!downloadVM.downloadHistory.contains { !$0.status.isActive })
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).fixedSize()
                .help("Удаляет неактивные записи и их незавершённые части; готовые видео на диске остаются")
        }
        .buttonStyle(.borderless)
    }

    @ViewBuilder private var rows: some View {
        if downloadVM.downloadHistory.isEmpty {
            Text("Здесь появятся загруженные видео.").foregroundStyle(.secondary).font(.callout)
                .frame(maxWidth: .infinity, minHeight: 60)
        }
        ForEach(orderedItems) { item in
            DownloadRow(item: item, downloadVM: downloadVM, player: player, compact: sidebar) { removeRecord in
                deletion = Deletion(items: [item], removeRecord: removeRecord)
            }
        }
    }
}

private struct DownloadRow: View {
    let item: DownloadItem
    @ObservedObject var downloadVM: DownloadViewModel
    let player: PlayerViewModel
    let compact: Bool
    let requestDeletion: (_ removeRecord: Bool) -> Void
    @Environment(\.openWindow) private var openWindow
    @State private var hoveringStatus = false

    private var hasFileOnDisk: Bool {
        guard let file = item.filePath else { return false }
        return FileManager.default.fileExists(atPath: file.path)
    }
    private var hasFile: Bool { item.status == .completed && hasFileOnDisk }
    private var watched: Bool { item.watched == true }
    private var resumePosition: Double? {
        PlaybackResume.position(saved: item.playbackPosition, duration: item.playbackDuration)
    }

    /// Plays in the app's own window; if the local file is present it plays locally,
    /// otherwise it immediately streams online without showing an error dialog.
    private func watch() {
        if hasFileOnDisk {
            player.open(item)
            openWindow(id: "player")
            NSApp.activate()
        } else {
            player.streamItem(item)
            openWindow(id: "player")
            NSApp.activate()
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Button { downloadVM.select(item, !item.isSelected) } label: {
                if item.isSelected {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor)
                } else if hoveringStatus || !downloadVM.selectedItems.isEmpty {
                    Image(systemName: "circle").foregroundStyle(.secondary)
                } else {
                    Image(systemName: item.displayState.symbol).foregroundStyle(stateColor)
                }
            }
            .font(.system(size: 17)).buttonStyle(.borderless).frame(width: 18).padding(.top, 2)
            .onHover { hoveringStatus = $0 }
            .disabled(downloadVM.removingIDs.contains(item.id))
            .accessibilityLabel(item.isSelected ? "Снять выбор: \(item.movieName)" : "Выбрать: \(item.movieName)")
            .accessibilityValue("\(item.displayState.label). \(item.isSelected ? "Выбрано" : "Не выбрано")")
            .help("\(item.displayState.label). Нажмите, чтобы \(item.isSelected ? "снять выбор" : "выбрать для массовых действий").")
            PosterThumbnail(item: item, downloadVM: downloadVM, compact: compact)
            AdaptiveDownloadRowLayout {
                details
                controls
            }
            .frame(maxWidth: .infinity)
        }
        .padding(compact ? 6 : 12)
        .background(compact ? Color.clear : Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { watch() }
        .contextMenu { actions }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(item.movieName).font(.callout.weight(.medium)).lineLimit(compact ? 2 : nil)
                .foregroundStyle(watched ? .secondary : .primary).help(item.movieName)
            Text(statusLine).font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(2)
            if item.displayState != .restartRequired && item.displayState != .unavailable &&
                (item.status == .downloading || (item.status != .completed && item.progress > 0 && item.resume != nil)) {
                ProgressView(value: Double(min(100, max(0, item.progress))), total: 100)
                    .controlSize(.small).tint(item.status == .downloading ? .accentColor : .secondary)
            }
            if let message = item.errorMessage {
                Text(message).font(.caption).foregroundStyle(.orange).lineLimit(3).textSelection(.enabled)
            }
            if let note = item.note { Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(3) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var stateColor: Color {
        switch item.displayState {
        case .downloaded: return .green
        case .downloading, .streamed: return .accentColor
        case .paused, .restartRequired, .retryableError: return .orange
        case .unavailable: return .red
        case .queued, .stopped: return .secondary
        }
    }

    /// Primary actions and explicit cleanup; secondary actions remain in «…».
    @ViewBuilder private var controls: some View {
        Group {
            if downloadVM.removingIDs.contains(item.id) {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Удаляем…").foregroundStyle(.secondary)
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) { primaryActions; secondaryControls }
                        .fixedSize()
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) { primaryActions }.fixedSize()
                        HStack(spacing: 6) { secondaryControls }.fixedSize()
                    }
                }
            }
        }
        .buttonStyle(.bordered).controlSize(.small).labelStyle(.titleAndIcon)
    }

    @ViewBuilder private var secondaryControls: some View {
        if item.spec != nil && item.status != .completed {
            Menu {
                Button("По умолчанию (\(downloadVM.parallelism))") { downloadVM.setParallelism(nil, for: item) }
                Divider()
                ForEach(1...16, id: \.self) { value in
                    Button { downloadVM.setParallelism(value, for: item) } label: {
                        if item.parallelism == value { Label("\(value)", systemImage: "checkmark") }
                        else { Text("\(value)") }
                    }
                }
            } label: { Text("Потоки: \(downloadVM.parallelism(for: item))") }
                .menuStyle(.button).fixedSize()
                .help("Потоки этого видео. Новые запросы используют изменённый лимит без перезапуска загрузки.")
        }
        if item.status != .completed && item.status != .streamed {
            Button(role: .destructive) { requestDeletion(true) } label: { Label("Удалить", systemImage: "trash") }
                .help("Остановить загрузку и удалить все её временные данные")
        } else if item.status == .streamed {
            Button(role: .destructive) { downloadVM.remove(item) } label: { Label("Удалить", systemImage: "trash") }
                .help("Удалить запись из списка")
        }
        menu
    }

    /// With a bookmark: the whole video, or only the part that is left to watch.
    private var downloadChoice: some View { downloadChoice("Скачать") }

    @ViewBuilder private func downloadChoice(_ title: String) -> some View {
        if let resume = resumePosition {
            Menu {
                Button("Скачать целиком") { downloadVM.enqueueStreamForDownload(item) }
                Button("Скачать с \(PlaybackResume.clock(resume)) до конца") { downloadVM.enqueueStreamForDownload(item, from: resume) }
            } label: { Label(title, systemImage: "arrow.down.to.line") }
                .menuStyle(.button).fixedSize()
                .help("Скачать всё видео или только оставшуюся часть — с места, где вы остановились")
        } else {
            Button { downloadVM.enqueueStreamForDownload(item) } label: { Label(title, systemImage: "arrow.down.to.line") }
                .help("Скачать видео для просмотра в офлайне")
        }
    }

    private var canWatchOnline: Bool { item.spec != nil || item.streamURL != nil }

    @ViewBuilder private var primaryActions: some View {
        if item.displayState == .unavailable {
            Text("Невозможно продолжить").font(.caption).foregroundStyle(.red)
        } else if item.displayState == .restartRequired {
            // Nothing on disk, but the video is still online: watch it there or download again.
            if canWatchOnline {
                Button { watch() } label: { Label(resumePosition == nil ? "Смотреть онлайн" : "Продолжить онлайн", systemImage: "play.fill") }
            }
            if item.status == .completed && item.spec != nil {
                downloadChoice("Скачать снова")
            } else {
                Button { downloadVM.resume(item) } label: { Label("Скачать заново", systemImage: "arrow.clockwise") }
                    .help("Кеш или готовый файл удалён. Загрузка начнётся с нуля.")
            }
        } else {
        switch item.status {
        case .downloading:
            Button { downloadVM.pause(item) } label: { Label("Пауза", systemImage: "pause.fill") }
            Button { downloadVM.cancel(item) } label: { Label("Остановить", systemImage: "stop.fill") }
        case .queued:
            Button { downloadVM.pause(item) } label: { Label("Пауза", systemImage: "pause.fill") }
            queueButtons
        case .paused, .cancelled:
            Button { downloadVM.resume(item) } label: { Label(compact ? "Докачать" : "Продолжить скачивание", systemImage: "arrow.down.to.line") }
                .disabled(item.spec == nil)
            if item.status == .paused { queueButtons }
        case .failed:
            if item.spec != nil {
                Button { downloadVM.resume(item) } label: { Label("Попробовать снова", systemImage: "arrow.clockwise") }
            }
        case .streamed:
            Button { watch() } label: {
                Label(resumePosition == nil ? "Смотреть" : "Продолжить", systemImage: "play.fill")
            }
            if item.spec != nil { downloadChoice }
        case .completed:
            Button { watch() } label: { Label(resumePosition == nil ? "Смотреть" : "Продолжить", systemImage: "play.fill") }
            if hasFileOnDisk {
                Button { downloadVM.openInFinder(item) } label: { Label("В Finder", systemImage: "folder") }
            } else if item.spec != nil {
                downloadChoice
            }
        }
        }
    }

    @ViewBuilder private var queueButtons: some View {
        if let position = downloadVM.queueIndex(item), position.count > 1 {
            Button { downloadVM.moveToFront(item) } label: { Image(systemName: "arrow.up.to.line") }
                .help("Скачать первым — начать сейчас с сохранением частей других загрузок")
                .disabled(position.index == 0 && item.status == .queued && !downloadVM.downloadHistory.contains { $0.status == .downloading })
            Button { downloadVM.move(item, by: -1) } label: { Image(systemName: "chevron.up") }
                .help("Выше в очереди").disabled(position.index == 0)
            Button { downloadVM.move(item, by: 1) } label: { Image(systemName: "chevron.down") }
                .help("Ниже в очереди").disabled(position.index == position.count - 1)
        }
    }

    private var menu: some View {
        Menu { actions } label: { Image(systemName: "ellipsis") }
            .menuStyle(.button).menuIndicator(.hidden).fixedSize()
            .help("Действия")
    }

    @ViewBuilder private var actions: some View {
        if hasFileOnDisk {
            Button("Смотреть") { watch() }
            Button("Открыть во внешнем плеере") { downloadVM.openExternal(item) }
            Button("Показать в Finder") { downloadVM.openInFinder(item) }
            Button(watched ? "Снять отметку «Просмотрено»" : "Отметить как просмотренное") { downloadVM.setWatched(item, !watched) }
            Divider()
        } else {
            Button(resumePosition == nil ? "Смотреть онлайн" : "Продолжить онлайн") { watch() }
            if item.spec != nil && (item.status == .streamed || item.status == .completed) {
                Button("Скачать целиком") { downloadVM.enqueueStreamForDownload(item) }
                if let resume = resumePosition {
                    Button("Скачать с \(PlaybackResume.clock(resume)) до конца") { downloadVM.enqueueStreamForDownload(item, from: resume) }
                }
            }
            Button(watched ? "Снять отметку «Просмотрено»" : "Отметить как просмотренное") { downloadVM.setWatched(item, !watched) }
            Divider()
        }
        if item.spec != nil && item.status != .completed {
            Button("Скачать первым") { downloadVM.moveToFront(item) }
                .disabled(downloadVM.removingIDs.contains(item.id) || item.displayState == .unavailable)
        }
        if item.status == .downloading || item.status == .queued { Button("Остановить") { downloadVM.cancel(item) } }
        if item.status.isActive || item.status == .cancelled {
            Divider()
        }
        if hasFile {
            Button("Удалить файл видео…", role: .destructive) { requestDeletion(false) }
        }
        if item.status != .completed {
            Button("Удалить загрузку и части…", role: .destructive) { requestDeletion(true) }
                .disabled(downloadVM.removingIDs.contains(item.id))
        } else {
            Button("Удалить запись") { downloadVM.remove(item) }.help("Готовое видео на диске остаётся")
                .disabled(downloadVM.removingIDs.contains(item.id))
            if hasFile { Button("Удалить запись и видео…", role: .destructive) { requestDeletion(true) } }
        }
    }

    private var statusLine: String {
        if item.displayState == .unavailable { return "Невозможно продолжить — откройте карточку заново" }
        if item.displayState == .restartRequired {
            guard item.status == .completed else { return "Нужно скачать заново — кеш или файл удалён / повреждён" }
            var parts = ["Файл удалён"]
            if let resume = resumePosition { parts.append("смотрели до " + PlaybackResume.clock(resume)) }
            if canWatchOnline { parts.append("можно смотреть онлайн") }
            return parts.joined(separator: " · ")
        }
        var parts = [item.displayState.label]
        if item.status != .streamed, let start = item.spec?.startTime { parts.append("с " + PlaybackResume.clock(start) + " до конца") }
        switch item.status {
        case .completed:
            if !hasFileOnDisk { parts = ["Файл не на диске (доступен онлайн)"] }
            else if watched { parts.append("просмотрено") }
            if let resume = resumePosition { parts.append("смотрели до " + PlaybackResume.clock(resume)) }
            if !item.timeSpend.isEmpty, hasFileOnDisk { parts.append(item.timeSpend) }
            if let ext = item.filePath?.pathExtension, !ext.isEmpty, hasFileOnDisk { parts.append(ext.uppercased()) }
        case .streamed:
            if watched { parts.append("просмотрено") }
            else if let resume = resumePosition { parts.append("смотрели до " + PlaybackResume.clock(resume)) }
            if let duration = item.playbackDuration, duration > 0 {
                parts.append(PlaybackResume.clock(duration))
            }
            parts.append("Онлайн")
        case .downloading:
            if let stage = item.stage { parts = [stage]; break }
            if let speed = item.speed { parts.append(Self.bytes(Int64(speed)) + "/с") }
            if let done = item.bytesDone, done > 0 {
                parts.append(item.estimatedBytes.map { "\(Self.bytes(done)) из ~\(Self.bytes($0))" } ?? Self.bytes(done))
            }
            if let remaining = item.remainingSeconds { parts.append("осталось " + Self.eta(remaining)) }
        case .queued, .paused, .cancelled, .failed:
            if item.status != .cancelled && item.status != .failed, let position = downloadVM.queueIndex(item) {
                parts.append("№\(position.index + 1) в очереди")
            }
            if let done = item.bytesDone, done > 0, item.resume != nil { parts.append("получено \(Self.bytes(done)) · \(item.progress)%") }
        }
        return parts.joined(separator: " · ")
    }

    static func bytes(_ value: Int64) -> String { ByteCountFormatter.string(fromByteCount: value, countStyle: .file) }

    static func eta(_ seconds: Double) -> String {
        let minutes = Int((seconds / 60).rounded(.up))
        if minutes < 1 { return "меньше минуты" }
        return minutes < 60 ? "~\(minutes) мин" : "~\(minutes / 60) ч \(minutes % 60) мин"
    }
}

/// Keeps actions at the trailing edge when they fit, while reserving useful
/// title space. In a narrow sidebar the exact same controls move below the text.
private struct AdaptiveDownloadRowLayout: Layout {
    private let gap: CGFloat = 12
    private let minimumTextWidth: CGFloat = 320

    private func metrics(width: CGFloat, subviews: Subviews) -> (text: CGSize, actions: CGSize, inline: Bool) {
        let idealActions = subviews[1].sizeThatFits(.unspecified)
        let inline = width >= minimumTextWidth + gap + idealActions.width
        let actions = inline ? idealActions : subviews[1].sizeThatFits(ProposedViewSize(width: width, height: nil))
        let textWidth = inline ? width - actions.width - gap : width
        let text = subviews[0].sizeThatFits(ProposedViewSize(width: textWidth, height: nil))
        return (text, actions, inline)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 2 else { return .zero }
        let width = proposal.width ?? 640
        let value = metrics(width: width, subviews: subviews)
        return CGSize(width: width, height: value.inline ? max(value.text.height, value.actions.height)
                      : value.text.height + 8 + value.actions.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        let value = metrics(width: bounds.width, subviews: subviews)
        let textWidth = value.inline ? bounds.width - value.actions.width - gap : bounds.width
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.minY), anchor: .topLeading,
                          proposal: ProposedViewSize(width: textWidth, height: value.text.height))
        let x = value.inline ? bounds.maxX - value.actions.width : bounds.minX
        let y = value.inline ? bounds.midY - value.actions.height / 2 : bounds.minY + value.text.height + 8
        subviews[1].place(at: CGPoint(x: x, y: y), anchor: .topLeading,
                          proposal: ProposedViewSize(value.actions))
    }
}

/// The saved cover beside a row; a film glyph until it loads or when there is none.
private struct PosterThumbnail: View {
    let item: DownloadItem
    @ObservedObject var downloadVM: DownloadViewModel
    let compact: Bool
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                Color.secondary.opacity(0.15)
                Image(systemName: "film").foregroundStyle(.tertiary)
            }
        }
        .frame(width: compact ? 30 : 38, height: compact ? 45 : 57)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .accessibilityHidden(true)
        .task(id: item.spec?.posterURL ?? item.spec?.pageURL) { image = await downloadVM.poster(for: item) }
    }
}
