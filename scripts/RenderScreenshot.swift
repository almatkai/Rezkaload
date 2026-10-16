import AppKit
import SwiftUI

@main
struct RenderScreenshot {
    @MainActor static func main() async {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let targetDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "."
        let suite = "Rezkaload-Snapshot-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("SnapshotFiles-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            defaults.removePersistentDomain(forName: suite)
        }

        func dummyFile(_ name: String) -> URL {
            let file = tempDir.appendingPathComponent(name)
            try? Data([0, 1, 2, 3]).write(to: file)
            return file
        }

        // 1. Active download
        let dunaSpec = DownloadSpec(
            pageURL: URL(string: "https://rezka.ag/films/fiction/65432-dyuna-chast-vtoraya-2024.html")!,
            title: "Дюна: Часть вторая",
            year: "2024",
            folderTitles: [],
            voiceTitle: "Дубляж",
            qualityHeight: 1080
        )
        var duna = DownloadItem(streamSpec: dunaSpec, streamURL: URL(string: "https://stream.invalid/dune.m3u8")!, referer: nil, directoryURL: tempDir)
        duna.status = DownloadItem.DownloadStatus.downloading
        duna.progress = 68
        duna.bytesDone = 3_060_000_000
        duna.estimatedBytes = 4_500_000_000
        duna.speed = 18_500_000
        duna.remainingSeconds = 180
        duna.timeSpend = "осталось ~3 мин"

        // 2. Series: Breaking Bad (3 episodes)
        let bbURL = URL(string: "https://rezka.ag/series/drama/1234-vo-vse-tyazhkie-2008.html")!
        let ep1Spec = DownloadSpec(pageURL: bbURL, title: "Во все тяжкие", year: "2008", folderTitles: ["Сезон 1", "Серия 1"], voiceTitle: "LostFilm", qualityHeight: 1080)
        var ep1 = DownloadItem(streamSpec: ep1Spec, streamURL: URL(string: "https://stream.invalid/bb1.m3u8")!, referer: nil, directoryURL: tempDir)
        ep1.status = DownloadItem.DownloadStatus.completed
        ep1.filePath = dummyFile("bb_s01e01.mp4")
        ep1.playbackDuration = 3480
        ep1.playbackPosition = 1200
        ep1.timeSpend = "4.2 ГБ"

        let ep2Spec = DownloadSpec(pageURL: bbURL, title: "Во все тяжкие", year: "2008", folderTitles: ["Сезон 1", "Серия 2"], voiceTitle: "LostFilm", qualityHeight: 1080)
        var ep2 = DownloadItem(streamSpec: ep2Spec, streamURL: URL(string: "https://stream.invalid/bb2.m3u8")!, referer: nil, directoryURL: tempDir)
        ep2.status = DownloadItem.DownloadStatus.completed
        ep2.filePath = dummyFile("bb_s01e02.mp4")
        ep2.playbackDuration = 2880
        ep2.timeSpend = "3.8 ГБ"

        let ep3Spec = DownloadSpec(pageURL: bbURL, title: "Во все тяжкие", year: "2008", folderTitles: ["Сезон 1", "Серия 3"], voiceTitle: "LostFilm", qualityHeight: 1080)
        var ep3 = DownloadItem(streamSpec: ep3Spec, streamURL: URL(string: "https://stream.invalid/bb3.m3u8")!, referer: nil, directoryURL: tempDir)
        ep3.status = DownloadItem.DownloadStatus.completed
        ep3.filePath = dummyFile("bb_s01e03.mp4")
        ep3.playbackDuration = 2940
        ep3.timeSpend = "3.9 ГБ"

        // 3. Movie unwatched: Interstellar
        let interSpec = DownloadSpec(pageURL: URL(string: "https://rezka.ag/films/fiction/123-interstellar-2014.html")!, title: "Интерстеллар", year: "2014", folderTitles: [], voiceTitle: "Дубляж", qualityHeight: 1080)
        var interstellar = DownloadItem(streamSpec: interSpec, streamURL: URL(string: "https://stream.invalid/interstellar.m3u8")!, referer: nil, directoryURL: tempDir)
        interstellar.status = DownloadItem.DownloadStatus.completed
        interstellar.filePath = dummyFile("interstellar.mp4")
        interstellar.playbackDuration = 10140
        interstellar.playbackPosition = 4200
        interstellar.timeSpend = "12.4 ГБ"

        // 4. Movie watched: Oppenheimer
        let oppenSpec = DownloadSpec(pageURL: URL(string: "https://rezka.ag/films/drama/54321-oppenheimer-2023.html")!, title: "Оппенгеймер", year: "2023", folderTitles: [], voiceTitle: "Дубляж", qualityHeight: 1080)
        var oppenheimer = DownloadItem(streamSpec: oppenSpec, streamURL: URL(string: "https://stream.invalid/oppenheimer.m3u8")!, referer: nil, directoryURL: tempDir)
        oppenheimer.status = DownloadItem.DownloadStatus.completed
        oppenheimer.watched = true
        oppenheimer.filePath = dummyFile("oppenheimer.mp4")
        oppenheimer.playbackDuration = 10800
        oppenheimer.playbackPosition = 10750
        oppenheimer.timeSpend = "14.1 ГБ"

        let history = [duna, ep1, ep2, ep3, interstellar, oppenheimer]
        defaults.set(try! JSONEncoder().encode(history), forKey: "downloadHistory")

        let downloadsVM = DownloadViewModel(defaults: defaults, automaticallyStart: false)
        let playerVM = PlayerViewModel(downloadVM: downloadsVM)

        // Helper to snapshot a SwiftUI view
        func capture<V: View>(view: V, size: CGSize, fileName: String) async {
            let hosting = NSHostingView(rootView: view)
            hosting.frame = CGRect(origin: .zero, size: size)
            hosting.layoutSubtreeIfNeeded()

            let window = NSWindow(
                contentRect: CGRect(origin: .zero, size: size),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            window.contentView = hosting
            window.appearance = NSAppearance(named: .darkAqua)
            hosting.layoutSubtreeIfNeeded()

            try? await Task.sleep(for: .milliseconds(350))

            let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds)!
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            guard let png = rep.representation(using: .png, properties: [:]) else {
                fatalError("PNG encoding failed")
            }
            let fileURL = URL(fileURLWithPath: targetDir).appendingPathComponent(fileName)
            try! png.write(to: fileURL)
            print("SNAPSHOT_SAVED: \(fileURL.path)")
        }

        // 1. Normal redesign view
        let normalView = VStack(alignment: .leading, spacing: 0) {
            DownloadsList(downloadVM: downloadsVM, player: playerVM, sidebar: false, selecting: false)
        }
        .padding(20)
        .frame(width: 600, height: 820)
        .background(Color(nsColor: .windowBackgroundColor))
        .preferredColorScheme(.dark)

        await capture(view: normalView, size: CGSize(width: 600, height: 820), fileName: "downloads_redesign.png")

        // 2. Selection mode view
        downloadsVM.select(ep1, true)
        downloadsVM.select(ep2, true)
        let selectionView = VStack(alignment: .leading, spacing: 0) {
            DownloadsList(downloadVM: downloadsVM, player: playerVM, sidebar: false, selecting: true)
        }
        .padding(20)
        .frame(width: 600, height: 820)
        .background(Color(nsColor: .windowBackgroundColor))
        .preferredColorScheme(.dark)

        await capture(view: selectionView, size: CGSize(width: 600, height: 820), fileName: "downloads_selection_mode.png")
    }
}
