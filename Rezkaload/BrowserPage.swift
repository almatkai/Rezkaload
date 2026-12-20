import AppKit
import WebKit

/// Opens a card page in WebKit when its site lets only browsers in (a Cloudflare
/// challenge, AntiBot on kinogo mirrors). The window stays invisible while the check
/// passes by itself, and shows the page when the site wants a click from the user.
/// Cookies stay in WebKit's store, so the next page of the site usually opens at once.
@MainActor
final class BrowserPage: NSObject, NSWindowDelegate {
    static func load(_ url: URL) async throws -> HTTPDocument {
        let page = BrowserPage(url: url)
        defer { page.close() }
        return try await page.run()
    }

    /// How long the check may run unseen before the page is shown to the user.
    private static let hiddenFor: Duration = .seconds(4)
    /// How long the user has to finish the check.
    private static let shownFor: Duration = .seconds(180)

    private let url: URL
    private let web: WKWebView
    /// Off screen, but a real on-screen window to WebKit: a transparent or hidden one
    /// counts as invisible, and challenge scripts then never run.
    private let parked: NSWindow
    private var shown: NSWindow?
    private var closedByUser = false

    private init(url: URL) {
        self.url = url
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        // Without the Safari part, WebKit's user agent reads as an embedded browser,
        // and AntiBot turns it away as a bot even after the user's click.
        configuration.applicationNameForUserAgent = "Version/18.0 Safari/605.1.15"
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: 980, height: 720), configuration: configuration)
        parked = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 980, height: 720),
                          styleMask: [.borderless], backing: .buffered, defer: false)
        super.init()
        parked.isReleasedWhenClosed = false
        parked.isExcludedFromWindowsMenu = true
        parked.ignoresMouseEvents = true
        parked.contentView = web
        parked.orderBack(nil)
    }

    /// Moves the page into a normal window, for the user to pass the check.
    private func show() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 720),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "\(url.host ?? "Сайт") просит подтвердить, что вы не робот"
        window.isReleasedWhenClosed = false
        window.delegate = self
        parked.contentView = nil
        window.contentView = web
        window.center()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        parked.orderOut(nil)
        shown = window
    }

    private func run() async throws -> HTTPDocument {
        web.load(URLRequest(url: url))
        let clock = ContinuousClock()
        let start = clock.now
        while true {
            try await Task.sleep(for: .milliseconds(500))
            if closedByUser { throw MediaFailure("Проверка на сайте \(url.host ?? "") не пройдена: окно закрыто.") }
            if let document = try await finishedPage() { return document }
            let waited = clock.now - start
            if shown == nil, waited >= Self.hiddenFor { show() }
            if waited >= Self.hiddenFor + Self.shownFor {
                throw MediaFailure("Сайт \(url.host ?? "") так и не открылся после проверки «не робот».")
            }
        }
    }

    /// The page's HTML once it is loaded and is no longer the check.
    private func finishedPage() async throws -> HTTPDocument? {
        guard !web.isLoading, let current = web.url, current.scheme?.hasPrefix("http") == true else { return nil }
        let html = (try? await web.evaluateJavaScript("document.documentElement.outerHTML") as? String) ?? ""
        guard html.count > 512, !BotCheck.isCheck(html, status: 503) else { return nil }
        return HTTPDocument(data: Data(html.utf8), url: current, charset: "utf-8")
    }

    private func close() {
        web.stopLoading()
        for window in [parked, shown].compactMap({ $0 }) {
            window.delegate = nil
            window.orderOut(nil)
            window.close()
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        closedByUser = true
        return false
    }
}
