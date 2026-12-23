import AppKit
@_spi(Testing) import OfficeRender
import ScreenCaptureKit
import WebKit

/// Runs the page and the app's own office host in a window that is all but
/// invisible, takes no input and never becomes active.
///   window <url> <assets dir> <office dir> <picture dir>        checks
///   cpu    <url> <assets dir> <office dir> native|web walk|still [rounds] [seconds]
/// WebKit passes mouse moves without a button only to the key window. This
/// one says it is, while the user's keeps the focus.
final class TestWindow: NSWindow {
    var claimsKey = false
    override var isKeyWindow: Bool { claimsKey || super.isKeyWindow }
}

@MainActor
final class WindowRun: NSObject, WKNavigationDelegate {
    let window = TestWindow(contentRect: NSRect(x: 206, y: 69, width: 1100, height: 720), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    let page: WKWebView, host: NativeOfficeHost
    private let url: URL

    init(url: URL, assets: URL, office: URL, native: Bool) {
        self.url = url
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        page = WKWebView(frame: .zero, configuration: config)
        host = NativeOfficeHost(webView: page, assets: assets, office: office)
        super.init()
        page.navigationDelegate = self
        config.userContentController.add(host.handler, name: NativeOfficeHost.handlerName)
        allow(native)
        window.alphaValue = 0.02
        window.level = .floating
        window.isReleasedWhenClosed = false
        window.contentView = host.view
        host.follow(window)
        host.base = url
    }

    /// Who draws in pages loaded from now on, as OfficeWindow switches it.
    private func allow(_ native: Bool) {
        let scripts = page.configuration.userContentController
        scripts.removeAllUserScripts()
        // The same twelve people whoever draws them: eight at work, four not.
        scripts.addUserScript(WKUserScript(source: """
        window.__team = (list) => { const st = ['thinking', 'tool', 'typing', 'waiting', 'tool', 'thinking', 'tool', 'thinking', 'done', 'idle', 'done', 'idle'];
          return list.slice(0, 12).map((s, i) => ({ ...s, status: st[i], subagent: false, parentId: null, delegating: 0, bgTasks: 0, alive: true, activity: st[i] === 'tool' ? 'Bash: npm test' : null, lastEventAt: Date.now() - (i < 8 ? 1000 : 6e5), startedAt: i + 1 })); };
        """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        if native { scripts.addUserScript(WKUserScript(source: NativeOfficeHost.allowScript, injectionTime: .atDocumentStart, forMainFrameOnly: true)) }
        window.ignoresMouseEvents = true
        window.alphaValue = 0.02
        window.level = .floating
        window.isReleasedWhenClosed = false
        window.contentView = host.view
        host.follow(window)
        host.base = url
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { host.tearDown() }

    func js(_ s: String) async -> String {
        do { return String(describing: try await page.evaluateJavaScript(s) ?? "nil") } catch { return "ERR \(error)" }
    }
    func wait(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
    private func until(_ what: String, _ limit: Double = 12, _ test: String) async throws {
        let t = Date()
        while await js("!!(\(test))") != "1" {
            if -t.timeIntervalSinceNow > limit { throw Failure("never: \(what) (" + (await js("[officeKind,officeEl.className,office&&office.people&&office.people.size,office&&office.loadError,state.data.sessions.length].join()")) + ")") }
            await wait(0.05)
        }
    }
    private let settled = "typeof office!=='undefined'&&office&&!officeEl.classList.contains('loading')"

    func open() async throws -> Double {
        window.orderFrontRegardless()
        let t = Date()
        _ = await js("window.__old=1") // until the new page is there, the old one answers
        page.load(URLRequest(url: url))
        try await until("an office", 20, "!window.__old&&" + settled)
        return -t.timeIntervalSinceNow
    }

    func freeze() async { _ = await js("{const team=__team(state.data.sessions),u=office.update.bind(office);office.update=()=>u(team);u(team)};0") }

    // MARK: - Checks

    func check(_ dir: URL) async throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var bad = 0
        func expect(_ ok: Bool, _ what: String) { print(ok ? "PASS" : "FAIL", what); if !ok { bad += 1 } }
        let took = try await open()
        expect(took < 5, String(format: "first picture %.2fs after the load began", took))
        await freeze()
        await wait(4)
        expect(await js("officeKind") == "native:office", "the app draws the office")
        expect(await js("document.querySelectorAll('#office canvas').length") == "0", "no WebGL in the page")
        var r = host.report()
        expect(r?.people == 12 && r?.failure == nil, "twelve people in \(r?.room ?? "no room")")
        let shot1 = try await shot("1-light", dir)
        let box = await rect()
        let inside = colour(shot1, box.midX, box.midY), corner = colour(shot1, box.minX + 1, box.minY + 1), outside = colour(shot1, 4, 4)
        expect(inside != outside && corner == outside, "the picture shows through, corners are cut (page \(outside), corner \(corner), floor \(inside))")

        _ = await js("state.quality='mid';makeOffice();0")
        try await until("the 2D office", 10, settled + "&&officeKind==='mid'")
        expect(host.report() == nil, "2D: the native office is gone")
        _ = try await shot("2-2d", dir)
        _ = await js("state.quality='high';makeOffice();0")
        try await until("the native office again", 10, settled + "&&officeKind==='native:office'")
        await freeze()
        _ = await js("document.querySelector('#viewSeg button[data-v=\"list\"]').click();0")
        await wait(0.6)
        let still = host.report()?.frames ?? -1
        await wait(1)
        expect(host.report()?.frames == still, "the list view stops the drawing")
        _ = try await shot("3-list", dir)
        _ = await js("document.querySelector('#viewSeg button[data-v=\"office\"]').click();0")
        await wait(1)
        expect((host.report()?.frames ?? 0) > still, "and the office view starts it again")

        _ = await js("window.__onData=onData;window.__last=state.data;onData=()=>{};__onData({...__last,sessions:[]});0")
        await wait(0.6)
        let none = host.report()?.frames ?? -1
        await wait(1)
        expect(host.report()?.frames == none, "nobody there: no drawing")
        _ = await js("onData=__onData;onData(__last);0")
        await wait(1)
        expect((host.report()?.frames ?? 0) > none, "somebody comes: drawing again")

        window.appearance = NSAppearance(named: .darkAqua)
        await wait(1)
        r = host.report()
        expect(r?.room.hasSuffix("dark") == true && r?.people == 12, "dark: \(r?.room ?? "")")
        _ = try await shot("4-dark", dir)
        window.appearance = nil
        window.setContentSize(NSSize(width: 640, height: 420))
        await wait(1)
        _ = try await shot("5-small", dir)
        window.setContentSize(NSSize(width: 1100, height: 720))
        await wait(0.6)

        for (what, hide, back) in [
            ("covered", { @MainActor [self] in cover(true) }, { @MainActor [self] in cover(false) }),
            ("closed", { @MainActor [self] in window.orderOut(nil) }, { @MainActor [self] in window.orderFrontRegardless() }),
        ] {
            hide()
            await wait(1.5)
            let a = host.report()?.frames ?? -1
            await wait(1.5)
            let b = host.report()?.frames ?? -2
            back()
            await wait(1.5)
            expect(a == b && (host.report()?.frames ?? 0) > b, "\(what): no drawing until it is back")
        }

        _ = await js("location.reload();0")
        await wait(0.5)
        try await until("the office after a reload", 15, settled + "&&officeKind==='native:office'")
        expect(true, "a reload brings it back")
        for (native, kind) in [(false, "high:office"), (true, "native:office")] {
            allow(native)
            page.load(URLRequest(url: url))
            await wait(0.5)
            try await until("\(kind) in the same window", 20, settled + "&&officeKind==='\(kind)'")
            let gl = await js("document.querySelectorAll('#office canvas').length") != "0"
            expect(gl == !native && (host.report() != nil) == native, "switched to \(kind) in the same window")
        }
        // Too many at work for a baked room: the page takes over.
        _ = await js("{const many=Array.from({length:33},(_,i)=>({key:'claude:'+i,id:''+i,agent:'claude',status:'tool',startedAt:i,lastEventAt:Date.now()})),u=office.update.bind(office);office.update=()=>u(many);u(many)};0")
        try await until("WebGL for 33 people", 20, settled + "&&officeKind==='high:office'")
        expect(host.report() == nil && host.lastFailure?.contains("no baked room") == true, "33 at work: WebGL takes over (\(host.lastFailure ?? ""))")
        expect(await js("store.get('quality','')") == "high", "the saved quality is still high")
        _ = try await shot("6-webgl", dir)
        if bad > 0 { throw Failure("\(bad) checks failed") }
        print("all good")
    }

    private lazy var lid: NSWindow = {
        let w = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.backgroundColor = .white
        w.ignoresMouseEvents = true
        return w
    }()
    private func cover(_ on: Bool) {
        if on {
            lid.setFrame(window.frame.insetBy(dx: -4, dy: -4), display: false)
            window.level = .normal
            window.alphaValue = 1
            window.orderBack(nil)
            lid.order(.above, relativeTo: window.windowNumber)
        } else {
            lid.orderOut(nil)
            window.level = .floating
            window.alphaValue = 0.02
            window.orderFrontRegardless()
        }
    }

    func rect() async -> CGRect {
        let v = await js("(()=>{const r=officeEl.getBoundingClientRect();return [r.left+1,r.top+1,r.width-2,r.height-2].join()})()").split(separator: ",").compactMap { Double($0) }
        return v.count == 4 ? CGRect(x: v[0], y: v[1], width: v[2], height: v[3]) : .zero
    }

    private func colour(_ r: NSBitmapImageRep, _ x: Double, _ y: Double) -> String {
        let s = Double(r.pixelsWide) / window.frame.width, top = window.frame.height - page.frame.height
        guard let c = r.colorAt(x: Int(x * s), y: Int((y + top) * s))?.usingColorSpace(.sRGB) else { return "-" }
        return String(format: "#%02x%02x%02x", Int(c.redComponent * 255), Int(c.greenComponent * 255), Int(c.blueComponent * 255))
    }

    private func shot(_ name: String, _ dir: URL) async throws -> NSBitmapImageRep {
        // At 2% the capture has almost no colour depth.
        window.alphaValue = 1
        await wait(0.25)
        defer { window.alphaValue = 0.02 }
        guard let w = try await SCShareableContent.currentProcess.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else { throw Failure("own window cannot be captured") }
        let f = SCContentFilter(desktopIndependentWindow: w), k = SCStreamConfiguration()
        k.width = Int(f.contentRect.width * 2)
        k.height = Int(f.contentRect.height * 2)
        k.showsCursor = false
        k.ignoreShadowsSingleWindow = true
        let r = NSBitmapImageRep(cgImage: try await SCScreenshotManager.captureImage(contentFilter: f, configuration: k))
        try r.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("\(name).png"))
        return r
    }

    // MARK: - CPU

    func cpu(web: Bool, walk: Bool, rounds: Int, seconds: Double) async throws {
        _ = try await open()
        await freeze()
        // People off duty never rest, or never move again.
        let rule = walk ? "for(const p of o.people.values())if(p.mode==='wander'&&p.poi&&!p.path.length)p.until=0;" : "for(const p of o.people.values())if(p.mode==='wander'&&p.poi&&!p.path.length)p.until=Infinity;"
        if web {
            _ = await js("{const o=office,s=o.step,d=o.draw;window.__n=0;o.step=function(dt){s.call(this,dt);\(rule)};o.draw=function(){__n++;return d.call(this)}};0")
        } else {
            host.testScript("{const o=__sim,s=o.step;o.step=function(dt){s.call(this,dt);\(rule)}}")
        }
        func pid(_ o: NSObject, _ k: String) -> pid_t {
            let s = NSSelectorFromString(k)
            guard o.responds(to: s) else { return -1 }
            return unsafeBitCast(o.method(for: s), to: (@convention(c) (AnyObject, Selector) -> pid_t).self)(o, s)
        }
        let ids = [("web", pid(page, "_webProcessIdentifier")), ("gpu", pid(page, "_gpuProcessIdentifier")), ("net", pid(page.configuration.websiteDataStore, "_networkProcessIdentifier")), ("app", getpid())]
        await wait(walk ? 10 : 25) // everyone has settled
        var sums: [Double] = []
        for i in 1...rounds {
            let n0 = await frames(web), a = ids.map { used($0.1) }, r0 = host.report(), t = Date()
            await wait(seconds)
            let dt = -t.timeIntervalSinceNow, b = ids.map { used($0.1) }, n = Double(await frames(web) - n0) / dt, r1 = host.report()
            let each = zip(a, b).map { x, y in x.flatMap { x in y.map { ($0 - x) / dt * 100 } } }
            let ok = each[0] != nil && each[1] != nil && each[3] != nil && n >= (walk ? 28 : 4.5) && (walk || n < 8) && window.occlusionState.contains(.visible)
            let sum = each.compactMap { $0 }.reduce(0, +)
            if ok { sums.append(sum) }
            var line = String(format: "%@ %@ round %d %@ %.1f pictures/s, total %.1f%% [", web ? "WEB" : "NATIVE", walk ? "walk" : "still", i, ok ? "ok" : "INVALID", n, sum)
            line += zip(ids, each).map { String(format: "%@ %.1f", $0.0, $1 ?? -1) }.joined(separator: " ") + "]"
            if let r0, let r1, r1.frames > r0.frames { line += String(format: " %.2fms each, %.1f labels/s", (r1.seconds - r0.seconds) / Double(r1.frames - r0.frames) * 1000, Double(r1.labels - r0.labels) / dt) }
            print(line)
        }
        print(String(format: "%@ %@ average %.1f%% over %d rounds", web ? "WEB" : "NATIVE", walk ? "walk" : "still", sums.reduce(0, +) / Double(max(1, sums.count)), sums.count), host.lastFailure ?? "")
    }

    private func frames(_ web: Bool) async -> Int { web ? Int(await js("window.__n")) ?? 0 : host.report()?.frames ?? 0 }

    private func used(_ pid: pid_t) -> Double? {
        var u = rusage_info_v4(), tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        let r = withUnsafeMutablePointer(to: &u) { p in p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) } }
        return r == 0 ? Double(u.ri_user_time + u.ri_system_time) * Double(tb.numer) / Double(tb.denom) / 1e9 : nil
    }
}

@MainActor
func runWindow(_ work: @escaping @MainActor () async throws -> Void) -> Never {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    setvbuf(stdout, nil, _IOLBF, 0)
    Task { @MainActor in
        do { try await work(); exit(0) } catch {
            print("office-baker: \(error)")
            exit(1)
        }
    }
    app.run()
    exit(0)
}
