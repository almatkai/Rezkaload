import SwiftUI

struct ContentView: View {
    @ObservedObject var directoryVM: DirectoryViewModel
    @ObservedObject var downloadVM: DownloadViewModel
    @ObservedObject var player: PlayerViewModel
    @ObservedObject var watch: WatchTogetherController
    @StateObject private var media = MediaViewModel()
    @State private var showEpisodes = false
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow

    private var isLink: Bool {
        let value = media.link.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return value.hasPrefix("http://") || value.hasPrefix("https://")
    }

    /// Nothing to show yet: no placeholder, only the downloads list.
    private var hasContent: Bool {
        media.isSearching || media.isLoading || media.catalog != nil || media.searchResults != nil || media.errorMessage != nil
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                Text(media.catalog == nil ? "Поиск и предпросмотр" : "Карточка видео")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button { media.closePreview() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help("Закрыть карточку — загрузки продолжатся")
                    .accessibilityLabel("Закрыть карточку")
            }
            if media.searchResults != nil, media.catalog != nil || media.isLoading {
                Button { media.backToResults() } label: { Label("К результатам поиска", systemImage: "chevron.left") }
                    .buttonStyle(.link)
            }
            if media.isSearching {
                progress("Ищем на \(media.site.host ?? "сайте")…")
            } else if media.isLoading {
                progress("Получаем карточку и доступные озвучки…")
            } else if let catalog = media.catalog {
                movieCard(catalog)
            } else if let results = media.searchResults {
                searchResults(results)
            }
            if let message = media.errorMessage {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                    Text(message).font(.callout).textSelection(.enabled)
                    Spacer()
                    if media.catalog != nil { Button("Повторить") { media.resolve() } }
                }
                .padding(16).background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
            }
            if media.catalog != nil { saveControls }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "film.stack").font(.title2).foregroundStyle(.secondary)
                TextField("Ссылка на фильм/сериал, HLS .m3u8 или название для поиска", text: $media.link)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { media.submit() }
                    .accessibilityLabel("Ссылка или название")
                Button(isLink ? "Открыть" : "Найти") { media.submit() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(media.link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button {
                    player.chooseLocalVideo {
                        openWindow(id: "player")
                        NSApp.activate()
                    }
                } label: { Image(systemName: "folder") }
                    .help("Открыть видео с компьютера… (⌘O)")
                    .accessibilityLabel("Открыть видео с компьютера")
                Button { watch.showsMainSheet = true } label: { Image(systemName: "person.2") }
                    .help("Смотреть вместе… (⇧⌘W)").accessibilityLabel("Смотреть вместе")
                Button { openSettings() } label: { Image(systemName: "gearshape") }
                    .help("Настройки загрузок").accessibilityLabel("Настройки загрузок")
            }
            .padding(20)
            Divider()
            // Wide window with a card or search: downloads on the left, the card on the right.
            GeometryReader { geometry in
                if hasContent && geometry.size.width >= 1150 {
                    HStack(spacing: 0) {
                        VStack(spacing: 8) {
                            if watch.showsOffer { watchOffer.padding(.horizontal, 16).padding(.top, 16) }
                            DownloadsList(downloadVM: downloadVM, player: player, sidebar: true)
                        }
                            .frame(width: min(460, geometry.size.width * 0.36))
                        Divider()
                        ScrollView { content.padding(24) }
                    }
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            if hasContent {
                                content
                                Divider()
                            }
                            if watch.showsOffer { watchOffer }
                            DownloadsList(downloadVM: downloadVM, player: player, sidebar: false)
                        }
                        .padding(24)
                    }
                }
            }
            Divider()
            HStack(spacing: 12) {
                Label("Кеш загрузок: \(downloadVM.cacheSizeText)", systemImage: "internaldrive")
                    .monospacedDigit()
                    .help("Размер полученных частей, незавершённых .partial и временных MP4. Готовые видео и субтитры не учитываются.")
                if let warning = downloadVM.cacheAccessWarning {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).help(warning)
                }
                Spacer()
                Text("Удаление загрузки очищает её временные данные").foregroundStyle(.secondary)
            }
            .font(.caption).padding(.horizontal, 20).padding(.vertical, 10)
        }
        .frame(minWidth: 820, minHeight: 680)
        .alert(downloadVM.alertTitle, isPresented: $downloadVM.showAlert) {
            Button("OK", role: .cancel) {}
        } message: { Text(downloadVM.alertMessage) }
        .sheet(isPresented: $watch.showsMainSheet) { WatchTogetherView(watch: watch) }
        .environmentObject(watch)
        .sheet(isPresented: $showEpisodes) {
            EpisodeBatchSheet(episodes: media.episodes, voices: media.allVoiceTitles,
                              heights: media.source?.qualities.map(\.height) ?? [],
                              initialVoice: media.selectedVoice?.title, initialHeight: media.selectedQuality?.height,
                              initialGroup: media.folderChoices.dropLast().compactMap { choice in
                                  choice.nodes.first { $0.id == choice.selection }?.title
                              }.joined(separator: " · ")) { selected, voice, height in
                guard let directory = directoryVM.directory else { return }
                downloadVM.enqueue(media.specs(for: selected, voiceTitle: voice, height: height),
                                   catalog: media.catalog, directory: directory)
            }
        }
        .task {
            await downloadVM.askNotificationPermission()
            if ProcessInfo.processInfo.arguments.contains("--media-url"), media.catalog == nil { media.load() }
        }
        .task { await downloadVM.monitorCacheUsage() }
        // Closing a window must not delete files or release another job's folder lease.
    }

    private func progress(_ text: String) -> some View {
        HStack(spacing: 12) {
            ProgressView().controlSize(.small)
            Text(text).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, minHeight: 150)
    }

    private var watchOffer: some View {
        HStack(alignment: .top, spacing: 10) {
            if let descriptor = watch.media, let poster = downloadVM.cachedWatchPoster(descriptor) {
                Image(nsImage: poster).resizable().scaledToFill().frame(width: 40, height: 60)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            }
            VStack(alignment: .leading, spacing: 4) {
                if let descriptor = watch.media {
                    Text("\(watch.offerSender) смотрит «\(descriptor.title)»" + (descriptor.year.flatMap { $0.isEmpty ? nil : " (\($0))" } ?? ""))
                        .font(.callout.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                    Text(((descriptor.folderTitles ?? []) + [descriptor.voiceTitle,
                         descriptor.qualityHeight.flatMap { $0 > 0 ? "\($0)p" : nil }].compactMap { $0 }.filter { !$0.isEmpty }).joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let error = watch.offerError { Text(error).font(.caption).foregroundStyle(.red) }
            }.frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) {
                Button(watch.offerOpening ? "Открываем…" : watch.offerError != nil ? "Повторить" : watch.media?.kind == "local" ? "Выбрать файл…" : "Подключиться") {
                    watch.acceptOffer { openWindow(id: "player"); NSApp.activate() }
                }.buttonStyle(.borderedProminent).disabled(watch.offerOpening || !watch.connected)
                Button("Не сейчас") { watch.dismissOffer() }.buttonStyle(.bordered)
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
    }

    private func searchResults(_ results: [SearchResult]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(results.isEmpty ? "Ничего не найдено" : "Найдено: \(results.count)").font(.headline)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150, maximum: 190), spacing: 16, alignment: .top)], spacing: 18) {
                ForEach(results) { result in
                    Button { media.open(result) } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            poster(result.posterURL).frame(width: 150, height: 225)
                            Text(result.title).font(.callout.weight(.medium)).lineLimit(2).multilineTextAlignment(.leading)
                            Text([result.kind, result.info].filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            if !result.episodes.isEmpty {
                                Text(result.episodes).font(.caption).foregroundStyle(.secondary)
                            }
                        }.frame(width: 150, alignment: .leading).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(result.url.absoluteString)
                }
            }
        }
    }

    private func poster(_ url: URL?) -> some View {
        AsyncImage(url: url) { image in
            image.resizable().scaledToFill()
        } placeholder: {
            ZStack {
                Color(nsColor: .controlBackgroundColor)
                Image(systemName: "film").font(.largeTitle).foregroundStyle(.tertiary)
            }
        }
        .clipped().clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func movieCard(_ catalog: MediaCatalog) -> some View {
        HStack(alignment: .top, spacing: 24) {
            ZStack(alignment: .center) {
                poster(catalog.posterURL)
                if media.streamItem != nil {
                    Button { watchStream() } label: {
                        Circle()
                            .fill(.ultraThinMaterial)
                            .frame(width: 44, height: 44)
                            .overlay(
                                Image(systemName: "play.fill")
                                    .font(.title3)
                                    .foregroundStyle(.primary)
                                    .offset(x: 1.5)
                            )
                            .shadow(color: .black.opacity(0.35), radius: 4, x: 0, y: 2)
                    }
                    .buttonStyle(.plain)
                    .help("Смотреть онлайн")
                    .accessibilityLabel("Смотреть онлайн")
                }
            }
            .frame(width: 130, height: 195)
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(catalog.title).font(.system(size: 25, weight: .semibold)).textSelection(.enabled)
                    if !catalog.originalTitle.isEmpty {
                        Text(catalog.originalTitle).font(.title3).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    HStack {
                        if !catalog.year.isEmpty { Text(catalog.year) }
                        Text(catalog.directURL != nil ? "HLS-поток" : media.folderChoices.isEmpty ? "Фильм" : "Сериал")
                    }.font(.callout).foregroundStyle(.secondary)
                }
                if let origin = catalog.foundFor?.host, let host = catalog.pageURL.host {
                    Label("Ссылка вела на \(origin): там нет видео или его плеер не поддерживается, поэтому фильм открыт с \(host).", systemImage: "arrow.triangle.branch")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if !catalog.description.isEmpty {
                    Text(catalog.description).font(.callout).foregroundStyle(.secondary).lineLimit(3)
                        .help(catalog.description)
                }
                if !media.folderChoices.isEmpty {
                    HStack {
                        ForEach(media.folderChoices) { choice in
                            Picker(choice.label, selection: Binding(
                                get: { choice.selection }, set: { media.selectFolder($0, depth: choice.depth) }
                            )) {
                                ForEach(choice.nodes) { Text($0.title).tag($0.id) }
                            }
                        }
                    }
                }
                if !media.voices.isEmpty {
                    Picker("Озвучка", selection: Binding(get: { media.voiceID }, set: { media.selectVoice($0) })) {
                        ForEach(media.voices) { Text($0.title).tag($0.id) }
                    }
                }
                if media.isResolving {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Проверяем доступные качества…").foregroundStyle(.secondary)
                    }
                } else if let source = media.source {
                    HStack(spacing: 16) {
                        Picker("Качество", selection: Binding(get: { media.qualityID }, set: { media.selectQuality($0) })) {
                            ForEach(source.qualities) { Text($0.label).tag($0.id) }
                        }.frame(maxWidth: 210)
                        if let duration = source.duration {
                            Label(durationText(duration), systemImage: "clock").foregroundStyle(.secondary).font(.callout)
                        }
                        if !source.subtitles.isEmpty {
                            Label(source.subtitles.map(\.label).joined(separator: ", "), systemImage: "captions.bubble")
                                .foregroundStyle(.secondary).font(.callout).lineLimit(1)
                                .help("Доступные субтитры")
                        }
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var saveControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(directoryVM.directory?.path ?? "Выберите папку по умолчанию в настройках", systemImage: "folder")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .help(directoryVM.directory?.path ?? "")
                Spacer()
                Button("Настройки…") { openSettings() }
            }
            HStack(spacing: 12) {
                Text("Только доступные варианты плеера").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if !media.episodes.isEmpty {
                    Button { showEpisodes = true } label: { Label("Несколько серий…", systemImage: "list.bullet.rectangle") }
                        .disabled(media.source == nil || directoryVM.directory == nil)
                }
                Button {
                    if let spec = media.spec, let directory = directoryVM.directory {
                        downloadVM.enqueue([spec], catalog: media.catalog, directory: directory)
                    }
                } label: { Label("Скачать видео", systemImage: "arrow.down.to.line") }
                    .disabled(media.spec == nil || directoryVM.directory == nil)

                HStack {
                    Button { watchStream() } label: { Label("Смотреть онлайн", systemImage: "play.fill") }
                        .buttonStyle(.borderedProminent)
                        .disabled(media.streamItem == nil)
                        .help("Смотреть в плеере приложения без скачивания на диск")
                    Button {
                        guard watch.canShare else { watch.showsMainSheet = true; return }
                        watchStream(together: true)
                    } label: { Label("Смотреть вместе", systemImage: "person.2") }
                        .disabled(media.streamItem == nil)
                }
            }
        }
    }

    private func watchStream(together: Bool = false) {
        // The room is already showing this card: rejoin it where it is.
        if watch.isShowing(media.spec) { openWindow(id: "player"); NSApp.activate(ignoringOtherApps: true); return }
        guard let stream = media.streamItem else { return }
        var itemID: UUID?
        if let spec = media.spec {
            let item = downloadVM.recordStream(spec: spec, streamItem: stream, directory: directoryVM.directory)
            itemID = item.id
        }
        if !together { watch.watchAlone(removeFromRoom: watch.sharedByMe); player.setWatchManaged(false) }
        else { player.setWatchManaged(true) }
        player.stream(stream, downloadItemID: itemID, watchTogether: together)
        if together { watch.shareCurrentWhenConnected() }
        openWindow(id: "player")
        NSApp.activate(ignoringOtherApps: true)
    }

    private func durationText(_ value: Double) -> String {
        let seconds = Int(value)
        return String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }
}

/// Picks episodes, one voice and one quality for a batch of queued downloads.
struct EpisodeBatchSheet: View {
    let episodes: [EpisodeOption]
    let voices: [String]
    let heights: [Int]
    let onConfirm: ([EpisodeOption], String, Int) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var voice: String
    @State private var height: Int
    @State private var selected: Set<String>

    init(episodes: [EpisodeOption], voices: [String], heights: [Int], initialVoice: String?, initialHeight: Int?,
         initialGroup: String, onConfirm: @escaping ([EpisodeOption], String, Int) -> Void) {
        self.episodes = episodes; self.voices = voices; self.heights = heights; self.onConfirm = onConfirm
        let voice = initialVoice ?? voices.first ?? ""
        _voice = State(initialValue: voice)
        _height = State(initialValue: initialHeight ?? heights.first ?? 0)
        _selected = State(initialValue: Set(episodes.filter { $0.group == initialGroup && $0.voiceTitles.contains(voice) }.map(\.id)))
    }

    private var groups: [(title: String, episodes: [EpisodeOption])] {
        var order: [String] = []
        var map: [String: [EpisodeOption]] = [:]
        for episode in episodes {
            if map[episode.group] == nil { order.append(episode.group) }
            map[episode.group, default: []].append(episode)
        }
        return order.map { ($0, map[$0] ?? []) }
    }

    private var chosen: [EpisodeOption] { episodes.filter { selected.contains($0.id) && $0.voiceTitles.contains(voice) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Скачать несколько серий").font(.title2.weight(.semibold))
            HStack(spacing: 16) {
                Picker("Озвучка", selection: $voice) { ForEach(voices, id: \.self) { Text($0).tag($0) } }
                Picker("Качество", selection: $height) {
                    ForEach(heights, id: \.self) { Text($0 > 0 ? "\($0)p" : "Исходное").tag($0) }
                }.frame(width: 190)
            }
            Text("Если у серии нет выбранного качества, берётся ближайшее ниже.")
                .font(.caption).foregroundStyle(.secondary)
            List {
                ForEach(groups, id: \.title) { group in
                    Section {
                        ForEach(group.episodes) { episode in
                            let available = episode.voiceTitles.contains(voice)
                            Toggle(isOn: Binding(
                                get: { available && selected.contains(episode.id) },
                                set: { if $0 { selected.insert(episode.id) } else { selected.remove(episode.id) } }
                            )) {
                                HStack {
                                    Text(episode.title)
                                    if !available { Text("нет этой озвучки").font(.caption).foregroundStyle(.secondary) }
                                }
                            }.disabled(!available)
                        }
                    } header: {
                        HStack {
                            Text(group.title.isEmpty ? "Серии" : group.title)
                            Spacer()
                            let ids = group.episodes.filter { $0.voiceTitles.contains(voice) }.map(\.id)
                            Button(ids.allSatisfy(selected.contains) ? "Снять все" : "Выбрать все") {
                                if ids.allSatisfy(selected.contains) { selected.subtract(ids) } else { selected.formUnion(ids) }
                            }.buttonStyle(.link).disabled(ids.isEmpty)
                        }
                    }
                }
            }
            .frame(minHeight: 340)
            HStack {
                Text("Выбрано: \(chosen.count)").foregroundStyle(.secondary)
                Spacer()
                Button("Отмена", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Добавить в очередь") {
                    onConfirm(chosen, voice, height)
                    dismiss()
                }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(chosen.isEmpty)
            }
        }
        .padding(22)
        .frame(width: 560, height: 620)
    }
}
