import AppKit
import WebKit

/// Puts the native office behind a web view: listens to the page, turns the
/// web view transparent while the page wants it, and keeps the picture where
/// the page's office box is. `view` goes into the window; the web view fills
/// it, on top.
@MainActor
public final class NativeOfficeHost: NSObject {
    public let view = NSView()
    /// The server whose page may talk to us.
    public var base: URL?
    /// Why the last office gave up, for whoever wonders.
    public private(set) var lastFailure: String?

    private let webView: WKWebView
    private let assets: URL, office: URL
    private var stage = NSView()
    private var current: NativeOffice?
    private var generation = 0, mounts = 0
    private var box = CGRect.zero
    private let watchers = Watchers()

    /// Whether this Mac and this web view can do it at all. Transparency
    /// rests on a WebKit setting that is not public: ask before relying on it.
    public static func supported(_ webView: WKWebView, assets: URL?) -> Bool {
        guard #available(macOS 26, *), let assets, webView.responds(to: NSSelectorFromString("_setDrawsBackground:")) else { return false }
        return FileManager.default.fileExists(atPath: assets.appendingPathComponent("manifest.json").path)
    }

    public init(webView: WKWebView, assets: URL, office: URL) {
        self.webView = webView
        self.assets = assets
        self.office = office
        super.init()
        view.wantsLayer = true
        view.clipsToBounds = true
        webView.frame = view.bounds
        webView.autoresizingMask = [.width, .height]
        view.addSubview(webView)
        view.postsFrameChangedNotifications = true
        watch(NSView.frameDidChangeNotification, view) { $0.place() }
    }

    /// The page draws the office itself unless it finds this set.
    public static let allowScript = "window.__officeNative = true;"
    public static let handlerName = "officeNative"

    deinit { current?.close() }

    /// Call once `view` is in its window.
    public func follow(_ window: NSWindow) {
        watch(NSWindow.didChangeOcclusionStateNotification, window) { $0.showing() }
        watch(NSWindow.didChangeBackingPropertiesNotification, window) { $0.layoutAgain() }
    }

    private func watch(_ name: Notification.Name, _ object: AnyObject, _ then: @escaping @MainActor (NativeOfficeHost) -> Void) {
        watchers.all.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self { then(self) } }
        })
    }

    /// Nobody waits for a picture while the window cannot be seen.
    private func showing() {
        guard let current else { return }
        current.setVisible(window: onScreen)
        send("window", ["on": onScreen], generation)
    }

    private var onScreen: Bool { view.window.map { $0.occlusionState.contains(.visible) } ?? false }

    /// The page is gone (another load, a crash): so is its office.
    public func tearDown() {
        current?.close()
        current = nil
        again = nil
        stage.removeFromSuperview()
        stage = NSView() // or the old one keeps all its layers until the next
        setTransparent(false)
    }

    public func report() -> NativeOffice.Report? { current?.currentReport() }
    @_spi(Testing) public func testScript(_ s: String) { _ = try? current?.ask(s) }

    /// Hit areas from the office box's top left, topmost last.
    @_spi(Testing) public func hitAreas() -> [(key: String, rect: CGRect)] { current?.hitAreas() ?? [] }
    /// Azimuth, polar angle, zoom and target.
    @_spi(Testing) public func cameraState() -> [Float] { current?.view() ?? [] }

    private func setTransparent(_ on: Bool) {
        webView.setValue(!on, forKey: "drawsBackground")
        webView.underPageBackgroundColor = on ? .clear : nil
        if !on { view.layer?.backgroundColor = nil }
    }

    // MARK: - From the page

    /// What to register under `handlerName`. The web view keeps its handlers
    /// alive, and this one does not keep us.
    public var handler: any WKScriptMessageHandler { Handler(self) }
    private final class Handler: NSObject, WKScriptMessageHandler {
        weak var host: NativeOfficeHost?
        init(_ host: NativeOfficeHost) { self.host = host }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) { host?.receive(message) }
    }

    private func receive(_ message: WKScriptMessage) {
        let o = message.frameInfo.securityOrigin
        guard message.frameInfo.isMainFrame, let base, o.protocol == base.scheme, o.host == base.host, o.port == base.port ?? 0,
              let (gen, m) = OfficeMessage.parse(message.body) else { return }
        if m == .mount { mount(gen) } else if gen == generation, current != nil { handle(m) }
    }

    private func mount(_ gen: Int) {
        tearDown()
        generation = gen
        // Every page counts from one, so a late word from an office that is
        // gone is known by our own number.
        mounts += 1
        let mine = mounts
        let made = NativeOffice(assets: assets, office: office) { [weak self] event in
            DispatchQueue.main.async { MainActor.assumeIsolated { if self?.mounts == mine { self?.tell(event, gen) } } }
        }
        current = made
        showing()
        stage = NSView()
        stage.layer = made.layer
        stage.wantsLayer = true
        stage.clipsToBounds = true
        view.addSubview(stage, positioned: .below, relativeTo: webView)
        setTransparent(true)
    }

    private var again: (() -> Void)?
    private func layoutAgain() { again?() }

    private func handle(_ m: OfficeMessage) {
        guard let current else { return }
        switch m {
        case .mount: break
        case .unmount: tearDown()
        case .layout(let box, let radius, let page, let panel, let dark):
            self.box = box
            current.layer.cornerRadius = radius
            view.layer?.backgroundColor = OfficeColor.css(page)
            again = { [weak self] in
                guard let self, let current = self.current else { return }
                current.layout(box, scale: self.view.window?.backingScaleFactor ?? 2, background: OfficeColor.css(panel) ?? CGColor(gray: dark ? 0.12 : 1, alpha: 1), dark: dark)
            }
            place()
            layoutAgain()
        case .sessions(let json): current.sessions(json)
        case .options(let showAgent, let offDuty): current.options(showAgent: showAgent, offDuty: offDuty)
        case .hold(let key): current.hold(key)
        case .visible(let on):
            stage.isHidden = !on
            current.setVisible(page: on)
        case .pointer(let kind, let at, let pans, let clicks): current.pointer(kind, at: at, pans: pans, clicks: clicks)
        case .wheel(let at, let dy): current.wheel(at: at, by: dy)
        }
    }

    /// Page points run down from the top; views run up.
    private func place() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stage.frame = CGRect(x: box.minX, y: view.bounds.height - box.maxY, width: box.width, height: box.height)
        CATransaction.commit()
    }

    // MARK: - To the page

    private func tell(_ event: NativeOffice.Event, _ gen: Int) {
        guard gen == generation, current != nil else { return }
        var data: [String: Any] = [:]
        let kind: String
        switch event {
        case .ready: kind = "ready"
        case .failed(let reason):
            kind = "failed"
            data["reason"] = reason
            lastFailure = reason
            NSLog("AgentDeck: native office failed: %@", reason)
        case .hover(let key, let at, let click):
            kind = "hover"
            data = ["key": key ?? NSNull(), "x": at.x, "y": at.y, "click": click]
        }
        send(kind, data, gen)
    }

    private func send(_ kind: String, _ data: [String: Any], _ gen: Int) {
        webView.callAsyncJavaScript("window.__officeNativeEvent?.(gen, kind, data)", arguments: ["gen": gen, "kind": kind, "data": data], in: nil, in: .page)
    }
}

/// Stops watching when its owner goes. (An isolated deinit could do it, but
/// needs Swift 6.2.)
private final class Watchers {
    var all: [any NSObjectProtocol] = []
    deinit { all.forEach(NotificationCenter.default.removeObserver) }
}
