import SwiftUI

/// Downloads as a sidebar list (wide window) or inline below the card.
struct DownloadsList: View {
    @ObservedObject var downloadVM: DownloadViewModel
    let player: PlayerViewModel
    let sidebar: Bool
    @State private var deletion: Deletion?

    private struct Deletion { let item: DownloadItem; let removeRecord: Bool }

    var body: some View {
        Group {
            if sidebar {
                List {
                    Section { rows } header: { header.padding(.bottom, 6) }
                }
                .listStyle(.sidebar)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    header
                    LazyVStack(spacing: 8) { rows }
                }
            }
        }
        .confirmationDialog(deletion?.item.status != .completed ? "Удалить незавершённую загрузку?"
                            : deletion?.removeRecord == true ? "Удалить запись и видео?" : "Удалить файл видео?",
                            isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
                            titleVisibility: .visible, presenting: deletion) { pending in
            Button(pending.item.status != .completed ? "Удалить загрузку и части"
                   : pending.removeRecord ? "Удалить запись и видео" : "Удалить файл", role: .destructive) {
                if pending.removeRecord { downloadVM.remove(pending.item, deleteData: true) }
                else { downloadVM.deleteFile(pending.item) }
            }
            Button("Отмена", role: .cancel) {}
        } message: { pending in
            Text(pending.item.status != .completed
                 ? "Скачивание остановится. Все полученные части и временные файлы этой загрузки будут удалены, запись исчезнет из списка. Для повторной загрузки нужно снова открыть карточку."
                 : pending.removeRecord ? "Видео и его субтитры будут перемещены в Корзину, запись исчезнет из списка."
                 : "Видео и его субтитры будут перемещены в Корзину. Запись останется — видео можно скачать снова.")
        }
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
        ForEach(downloadVM.downloadHistory) { item in
            DownloadRow(item: item, downloadVM: downloadVM, player: player, compact: sidebar) { removeRecord in
                deletion = Deletion(item: item, removeRecord: removeRecord)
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

    private var hasFile: Bool { item.status == .completed && item.filePath != nil }
    private var watched: Bool { item.watched == true }
    private var resumePosition: Double? {
        PlaybackResume.position(saved: item.playbackPosition, duration: item.playbackDuration)
    }

    /// Plays in the app's own window; the bookmark is kept by the player.
    private func watch() {
        guard downloadVM.playableFile(item) != nil else { return }
        player.open(item)
        openWindow(id: "player")
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            statusIcon.frame(width: 18).padding(.top, 2)
            AdaptiveDownloadRowLayout {
                details
                controls
            }
            .frame(maxWidth: .infinity)
        }
        .padding(compact ? 6 : 12)
        .background(compact ? Color.clear : Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { if hasFile { watch() } }
        .contextMenu { actions }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(item.movieName).font(.callout.weight(.medium)).lineLimit(compact ? 2 : nil)
                .foregroundStyle(watched ? .secondary : .primary).help(item.movieName)
            Text(statusLine).font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(2)
            if item.status == .downloading || (item.status != .completed && item.progress > 0 && item.resume != nil) {
                ProgressView(value: Double(min(100, max(0, item.progress))), total: 100)
                    .controlSize(.small).tint(item.status == .downloading ? .accentColor : .secondary)
            }
            if let message = item.errorMessage {
                Text(message).font(.caption).foregroundStyle(.orange).lineLimit(3).textSelection(.enabled)
            }
            if let note = item.note { Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(3) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var statusIcon: some View {
        switch item.status {
        case .downloading: ProgressView().controlSize(.mini)
        case .queued: Image(systemName: "clock").foregroundStyle(.secondary)
        case .paused: Image(systemName: "pause.circle").foregroundStyle(.secondary)
        case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .cancelled: Image(systemName: "stop.circle").foregroundStyle(.secondary)
        case .completed:
            if item.filePath == nil { Image(systemName: "trash").foregroundStyle(.secondary) }
            else {
                Button { downloadVM.setWatched(item, !watched) } label: {
                    Image(systemName: watched ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(watched ? Color.green : Color.secondary)
                }
                .buttonStyle(.borderless).help(watched ? "Просмотрено — снять отметку" : "Отметить как просмотренное")
            }
        }
    }

    /// Primary actions and explicit cleanup; secondary actions remain in «…».
    @ViewBuilder private var controls: some View {
        HStack(spacing: 6) {
            if downloadVM.removingIDs.contains(item.id) {
                ProgressView().controlSize(.mini)
                Text("Удаляем…").foregroundStyle(.secondary)
            } else {
                primaryActions
                if item.status != .completed {
                    Button(role: .destructive) { requestDeletion(true) } label: { Label("Удалить", systemImage: "trash") }
                        .help("Остановить загрузку и удалить все её временные данные")
                }
                menu
            }
        }
        .buttonStyle(.bordered).controlSize(.small).labelStyle(.titleAndIcon)
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder private var primaryActions: some View {
        switch item.status {
        case .downloading:
            Button { downloadVM.pause(item) } label: { Label("Пауза", systemImage: "pause.fill") }
            Button { downloadVM.cancel(item) } label: { Label("Остановить", systemImage: "stop.fill") }
        case .queued:
            Button { downloadVM.pause(item) } label: { Label("Пауза", systemImage: "pause.fill") }
            queueButtons
        case .paused, .cancelled:
            Button { downloadVM.resume(item) } label: { Label("Продолжить скачивание", systemImage: "arrow.down.to.line") }
                .disabled(item.spec == nil)
            if item.status == .paused { queueButtons }
        case .failed:
            if item.spec != nil {
                Button { downloadVM.resume(item) } label: { Label("Попробовать снова", systemImage: "arrow.clockwise") }
            }
        case .completed:
            if hasFile {
                Button { watch() } label: { Label(resumePosition == nil ? "Смотреть" : "Продолжить", systemImage: "play.fill") }
                Button { downloadVM.openInFinder(item) } label: { Label("В Finder", systemImage: "folder") }
            } else if item.spec != nil {
                Button { downloadVM.resume(item) } label: { Label("Скачать снова", systemImage: "arrow.down.to.line") }
            }
        }
    }

    @ViewBuilder private var queueButtons: some View {
        if let position = downloadVM.queueIndex(item), position.count > 1 {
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
        if hasFile {
            Button("Смотреть") { watch() }
            Button("Открыть во внешнем плеере") { downloadVM.openExternal(item) }
            Button("Показать в Finder") { downloadVM.openInFinder(item) }
            Button(watched ? "Снять отметку «Просмотрено»" : "Отметить как просмотренное") { downloadVM.setWatched(item, !watched) }
            Divider()
        }
        if let position = downloadVM.queueIndex(item), position.index > 0 {
            Button("Первым в очереди") { downloadVM.moveToFront(item) }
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
        var parts = [item.status.label]
        switch item.status {
        case .completed:
            if item.filePath == nil { parts = ["Файл удалён"] }
            else if watched { parts.append("просмотрено") }
            if let resume = resumePosition { parts.append("смотрели до " + PlaybackResume.clock(resume)) }
            if !item.timeSpend.isEmpty, item.filePath != nil { parts.append(item.timeSpend) }
            if let ext = item.filePath?.pathExtension, !ext.isEmpty { parts.append(ext.uppercased()) }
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
        let actions = subviews[1].sizeThatFits(.unspecified)
        let inline = width >= minimumTextWidth + gap + actions.width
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
