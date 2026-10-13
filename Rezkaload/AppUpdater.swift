import SwiftUI
import Combine
import Sparkle

/// Native, signed in-app updates. Sparkle owns discovery, download progress,
/// archive verification, privileged installation when needed, and relaunch.
@MainActor
final class AppUpdater: NSObject, ObservableObject, SPUUpdaterDelegate {
    @Published private(set) var canCheckForUpdates = false
    @Published private(set) var automaticallyChecksForUpdates = false
    private weak var downloads: DownloadViewModel?
    private var controller: SPUStandardUpdaterController!
    private var observations = Set<AnyCancellable>()
    private var installationTask: Task<Void, Never>?

    init(downloads: DownloadViewModel) {
        self.downloads = downloads
        super.init()
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
        controller.updater.publisher(for: \.canCheckForUpdates)
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.canCheckForUpdates = $0 }
            .store(in: &observations)
        controller.updater.publisher(for: \.automaticallyChecksForUpdates)
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.automaticallyChecksForUpdates = $0 }
            .store(in: &observations)
    }

    func checkForUpdates() { controller.checkForUpdates(nil) }
    func setAutomaticChecks(_ enabled: Bool) { controller.updater.automaticallyChecksForUpdates = enabled }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        guard let downloads else { return false }
        installationTask = Task {
            await downloads.prepareForAppUpdate()
            guard !Task.isCancelled else { return }
            installHandler()
        }
        return true
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        let pending = installationTask
        installationTask = nil
        pending?.cancel()
        Task { [weak downloads] in
            if let pending { await pending.value }
            downloads?.cancelAppUpdatePreparation()
        }
    }

    #if DEBUG
    // Loopback-only override for signed local update tests. Release builds always
    // use the HTTPS feed embedded in Info.plist; no arbitrary feed override ships.
    func feedURLString(for updater: SPUUpdater) -> String? {
        guard let value = ProcessInfo.processInfo.environment["REZKALOAD_TEST_UPDATE_FEED"],
              let url = URL(string: value), url.scheme == "http",
              ["localhost", "127.0.0.1", "::1"].contains(url.host ?? "") else { return nil }
        return url.absoluteString
    }
    #endif
}
