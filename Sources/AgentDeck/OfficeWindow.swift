import AppKit
import Combine
import OfficeRender
import WebKit

/// The resident window showing the 3D office. Closing it only hides it —
/// the server keeps running, so reopening is instant and the scene keeps
/// its state — and whether it was open is remembered across launches.
@MainActor
final class OfficeWindowController: NSWindowController, NSWindowDelegate, WKNavigationDelegate {
    static let openDefaultsKey = "officeWindowOpen"
    /// The managed window always opens the 3D view, and shows sub-sessions
    /// so a Codex launched by Claude is visible the first time.
    private static let query = "/?view=office&quality=high&sub=1"

    private let server: OfficeServer
    private let webView: WKWebView
    /// Draws the 3D office itself, behind the page. nil where that cannot
    /// work; the page then draws it with WebGL.
    private let native: NativeOfficeHost?
    /// `defaults write com.tonyhoang.agentdeck officeRenderer web` goes back
    /// to WebGL; read again every time the window is opened.
    private static let rendererDefaultsKey = "officeRenderer"
    private var nativeOn = false
    private var statusObserver: AnyCancellable?
    /// What the web view is showing: the office at this base URL, or nil
    /// for the status page. A server restart on another port changes it.
    private var loadedBase: URL?

    init(server: OfficeServer) {
        self.server = server
        let config = WKWebViewConfiguration()
        let messages = WeakMessageHandler()
        config.userContentController.add(messages, name: "office")
        webView = WKWebView(frame: .zero, configuration: config)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        window.title = "Agent Office"
        window.minSize = NSSize(width: 320, height: 200)
        window.isReleasedWhenClosed = false
        let assets = Self.nativeAssets(), office = OfficeServer.officeDirectory()
        if let assets, let office, NativeOfficeHost.supported(webView, assets: assets) {
            let host = NativeOfficeHost(webView: webView, assets: assets, office: office)
            config.userContentController.add(host.handler, name: NativeOfficeHost.handlerName)
            window.contentView = host.view
            host.follow(window)
            native = host
        } else {
            window.contentView = webView
            native = nil
        }
        window.center()
        // after center(): a saved frame, when there is one, wins
        window.setFrameAutosaveName("AgentDeckOffice")
        super.init(window: window)
        window.delegate = self
        webView.navigationDelegate = self
        applyRenderer()
        messages.onMessage = { [weak self] body in
            if body as? String == "retry" { self?.server.restart() }
        }
        statusObserver = server.$status
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                MainActor.assumeIsolated { self?.render(status) }
            }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// `activate: false` when restoring at login: reopen the window
    /// without stealing focus from whatever the user is doing.
    func showOffice(activate: Bool = true) {
        UserDefaults.standard.set(true, forKey: Self.openDefaultsKey)
        if applyRenderer(), loadedBase != nil {
            // Loading the page again also forgets an earlier failure.
            loadedBase = nil
            render(server.status)
        }
        if activate {
            showWindow(nil)
            window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        } else {
            window?.orderFront(nil)
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        UserDefaults.standard.set(false, forKey: Self.openDefaultsKey)
        return false
    }

    /// Tells pages loaded from now on who draws. True when that changed.
    @discardableResult private func applyRenderer() -> Bool {
        let want = native != nil && UserDefaults.standard.string(forKey: Self.rendererDefaultsKey) != "web"
        guard want != nativeOn else { return false }
        nativeOn = want
        let scripts = webView.configuration.userContentController
        scripts.removeAllUserScripts()
        if want { scripts.addUserScript(WKUserScript(source: NativeOfficeHost.allowScript, injectionTime: .atDocumentStart, forMainFrameOnly: true)) }
        return true
    }

    /// `AGENTDECK_NATIVE_OFFICE_DIR` (for running against a checkout) or the
    /// copy packaged into the app's Resources.
    private static func nativeAssets() -> URL? {
        if let override = ProcessInfo.processInfo.environment["AGENTDECK_NATIVE_OFFICE_DIR"] {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return Bundle.main.resourceURL?.appendingPathComponent("native-office", isDirectory: true)
    }

    private func render(_ status: OfficeServer.Status) {
        switch status {
        case .running(let base):
            guard base != loadedBase, let url = URL(string: Self.query, relativeTo: base)
            else { return }
            loadedBase = base
            native?.base = base
            webView.load(URLRequest(url: url))
        case .starting:
            loadedBase = nil
            showStatusPage(title: "Starting the office…", detail: nil, retry: false)
        case .failed(let reason):
            loadedBase = nil
            showStatusPage(title: "The office isn't running", detail: reason, retry: true)
        }
    }

    /// Whatever page comes next has no office yet.
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        native?.tearDown()
    }

    // A page that fails to load while the server is meant to be up (it
    // died between the ping and the request) is handled by the server's
    // restart; until then, say so instead of showing WebKit's blank page.
    // A cancelled load is just another load replacing it, not a failure.
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: any Error) {
        loadFailed(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        loadFailed(error)
    }

    private func loadFailed(_ error: any Error) {
        guard loadedBase != nil, (error as NSError).code != NSURLErrorCancelled else { return }
        loadedBase = nil
        showStatusPage(title: "Couldn't reach the office", detail: error.localizedDescription,
                       retry: true)
    }

    /// WebKit's content process can be killed (memory pressure with a 3D
    /// scene) and leaves a blank window; load the office again.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        let base = loadedBase
        native?.tearDown()
        loadedBase = nil
        render(base.map { .running($0) } ?? server.status)
    }

    /// The window shows our server and nothing else: the message handler is
    /// attached to every page it loads. Links elsewhere open in the browser.
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else { return decisionHandler(.cancel) }
        let sameServer = loadedBase.map { url.host == $0.host && url.port == $0.port } ?? false
        if sameServer || url.scheme == "about" {
            return decisionHandler(.allow)
        }
        if url.scheme == "http" || url.scheme == "https", navigationAction.navigationType == .linkActivated {
            NSWorkspace.shared.open(url)
        }
        decisionHandler(.cancel)
    }

    private func showStatusPage(title: String, detail: String?, retry: Bool) {
        let detailHTML = detail.map { "<p class=\"detail\">\(Self.escape($0))</p>" } ?? ""
        let button = retry
            ? "<button onclick=\"window.webkit.messageHandlers.office.postMessage('retry')\">Retry</button>"
            : ""
        let html = """
        <!doctype html><html><head><meta charset="utf-8">
        <style>
          :root { color-scheme: light dark; }
          body { font: 14px -apple-system, sans-serif; display: flex; align-items: center;
                 justify-content: center; height: 100vh; margin: 0; text-align: center; }
          h1 { font-size: 18px; font-weight: 600; }
          .detail { color: GrayText; max-width: 560px; white-space: pre-wrap; }
          button { font-size: 14px; padding: 6px 18px; margin-top: 8px; }
        </style></head>
        <body><div><h1>\(Self.escape(title))</h1>\(detailHTML)\(button)</div></body></html>
        """
        webView.loadHTMLString(html, baseURL: nil)
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }
}

/// `WKUserContentController` retains its handlers; routing through this
/// keeps it from retaining the window controller in a cycle.
@MainActor
private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    var onMessage: ((Any) -> Void)?

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        onMessage?(message.body)
    }
}
