import AppKit
@_spi(Testing) import OfficeRender
import WebKit

/// Real pointer events, handed straight to the web view: nothing on the
/// desktop moves and nothing takes the focus.
///   input <url> <assets dir> <office dir>
/// On a busy Mac an event may still get lost: run it again before believing a
/// single failure.
extension WindowRun {
    private func at(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x, y: page.frame.height - p.y) }

    private func mouse(_ type: NSEvent.EventType, _ p: CGPoint) {
        let e = NSEvent.mouseEvent(with: type, location: at(p), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: type == .mouseMoved ? 0 : 1, pressure: 1)!
        switch type {
        case .leftMouseDown: page.mouseDown(with: e)
        case .leftMouseDragged: page.mouseDragged(with: e)
        case .leftMouseUp: page.mouseUp(with: e)
        case .rightMouseDown: page.rightMouseDown(with: e)
        case .rightMouseDragged: page.rightMouseDragged(with: e)
        case .rightMouseUp: page.rightMouseUp(with: e)
        default:
            // AppKit gives these to the tracking areas' owners, not the view.
            let act = #selector(NSResponder.mouseMoved(with:))
            for t in page.trackingAreas where t.options.contains(.mouseMoved) {
                if let o = t.owner as? NSObject, o.responds(to: act) { o.perform(act, with: e) }
            }
        }
    }
    private func move(_ p: CGPoint) async { mouse(.mouseMoved, p); await wait(0.15) }
    private func click(_ p: CGPoint) async {
        await move(p)
        mouse(.leftMouseDown, p)
        await wait(0.03)
        mouse(.leftMouseUp, p)
        await wait(0.2)
    }
    private func drag(_ from: CGPoint, _ by: CGSize, right: Bool = false) async {
        await move(from)
        mouse(right ? .rightMouseDown : .leftMouseDown, from)
        for i in 1...8 {
            await wait(0.03)
            mouse(right ? .rightMouseDragged : .leftMouseDragged, CGPoint(x: from.x + by.width * Double(i) / 8, y: from.y + by.height * Double(i) / 8))
        }
        await wait(0.03)
        mouse(right ? .rightMouseUp : .leftMouseUp, CGPoint(x: from.x + by.width, y: from.y + by.height))
        await wait(0.1)
    }
    private func wheel(_ p: CGPoint, _ dy: Int32) async {
        await move(p)
        guard let c = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -dy, wheel2: 0, wheel3: 0) else { return }
        // Without a window of its own, an event's place in the window is its
        // place on the screen.
        let w = at(p)
        c.location = CGPoint(x: w.x, y: (NSScreen.screens.first?.frame.height ?? 0) - w.y)
        if let e = NSEvent(cgEvent: c) { page.scrollWheel(with: e) }
        await wait(0.15)
    }
    private func numbers(_ s: String) async -> [Double] { await js(s).split(separator: ",").compactMap { Double($0) } }
    /// Waits up to 1.5s for something that must become true.
    private func soon(_ test: () async -> Bool) async -> Bool {
        for _ in 0..<30 { if await test() { return true }; await wait(0.05) }
        return await test()
    }
    private func shown() async -> String { await js("tip.style.display==='block'?tipKey:''") }

    private func view(_ native: Bool) async -> [Double] {
        native ? host.cameraState().map(Double.init)
            : await numbers("[office.controls.getAzimuthalAngle(),office.controls.getPolarAngle(),office.camera.zoom,...office.controls.target.toArray()].join()")
    }
    /// The view glides on after a drag, by pictures drawn rather than by time:
    /// longer on a busy Mac.
    private func still(_ native: Bool) async {
        await wait(1)
        var last = await view(native), same = 0
        for _ in 0..<60 where same < 3 {
            await wait(0.25)
            let now = await view(native)
            same = zip(last, now).allSatisfy { abs($0 - $1) < 1e-4 } ? same + 1 : 0
            last = now
        }
    }

    /// The same drags and wheel turns whoever draws; where the view ends up.
    private func turnAround(native: Bool) async throws -> [Double] {
        _ = try await open()
        await freeze()
        await wait(1)
        let b = await rect(), c = CGPoint(x: b.midX, y: b.midY)
        await drag(c, CGSize(width: 90, height: 40))
        await still(native)
        await drag(CGPoint(x: c.x - 80, y: c.y), CGSize(width: 60, height: 35), right: true)
        await still(native)
        await wheel(CGPoint(x: b.minX + b.width * 0.7, y: b.minY + b.height * 0.3), -600)
        await wheel(CGPoint(x: b.minX + b.width * 0.3, y: b.minY + b.height * 0.6), 250)
        await still(native)
        return await view(native)
    }

    func input(_ browser: WindowRun) async throws {
        var bad = 0
        func expect(_ ok: Bool, _ what: String) { print(ok ? "PASS" : "FAIL", what); if !ok { bad += 1 } }

        // The real pointer, passing over the unseen window, would join in.
        let real = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .mouseEntered, .mouseExited, .cursorUpdate, .scrollWheel, .leftMouseDragged, .rightMouseDragged]) { _ in nil }
        defer { real.map(NSEvent.removeMonitor) }
        for w in [window, browser.window] {
            w.claimsKey = true
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: w)
        }
        let theirs = try await browser.turnAround(native: false)
        browser.window.orderOut(nil)
        let mine = try await turnAround(native: true)
        let text = [theirs, mine].map { $0.map { String(format: "%.3f", $0) }.joined(separator: " ") }.joined(separator: " / ")
        expect(theirs.count == 6 && mine.count == 6 && zip(theirs, mine).allSatisfy { abs($0 - $1) < 0.05 } && abs(theirs[0] - 0.143) > 0.2 && theirs[1] < 1.1 && abs(theirs[2] - 1.2) > 0.1,
               "turn, slide and zoom end where the browser's do (\(text))")
        let middle = CGPoint(x: 500, y: 400)
        for _ in 0..<4 { await wheel(middle, -3000) }
        expect(host.cameraState()[2] == 4, "zoom stops at 4")
        for _ in 0..<4 { await wheel(middle, 3000) }
        expect(host.cameraState()[2] == 0.6, "and at 0.6")
        await drag(CGPoint(x: 500, y: 300), CGSize(width: 0, height: 350))
        await still(true)
        expect(abs(host.cameraState()[1] - 0.35) < 1e-4, "looking down stops at 0.35")
        await drag(CGPoint(x: 500, y: 600), CGSize(width: 0, height: -450))
        await still(true)
        expect(abs(host.cameraState()[1] - 1.25) < 1e-4, "and level at 1.25")

        // A fresh view for pointing at people, once they have sat down.
        _ = try await open()
        await freeze()
        for _ in 0..<60 where host.report()?.rate ?? 30 > 6 { await wait(0.5) }
        let box = await rect(), inside = box.insetBy(dx: 3, dy: 3)
        // People at rest still change places now and then: always look again.
        func now() -> [(key: String, rect: CGRect)] { host.hitAreas().map { ($0.key, $0.rect.offsetBy(dx: box.minX, dy: box.minY)) } }
        func top(_ p: CGPoint) -> String? { now().last { $0.rect.contains(p) }?.key }
        let areas = now()
        let bodies = Array(areas.prefix(12)), labels = Array(areas.dropFirst(12))
        // Bodies, then the ends of labels wider than the person, then places
        // where two people overlap: whoever is drawn last is meant.
        var places = bodies.map { (0, CGPoint(x: $0.rect.midX, y: $0.rect.maxY - 8)) }
        places += labels.filter { $0.rect.width > 50 }.map { (1, CGPoint(x: $0.rect.minX + 3, y: $0.rect.midY)) }
        var pairs = 0
        for (i, a) in areas.enumerated() {
            for b in areas.dropFirst(i + 1) where b.key != a.key && pairs < 8 {
                let both = a.rect.intersection(b.rect)
                if both.width > 4, both.height > 4 { places.append((2, CGPoint(x: both.midX, y: both.midY))); pairs += 1 }
            }
        }
        var tried = [0, 0, 0], wrong: [String] = []
        for (kind, p) in places where inside.contains(p) {
            await move(p)
            tried[kind] += 1
            if await !soon({ await shown() == top(p) ?? "" }) { wrong.append("\(p): \(await shown()), not \(top(p) ?? "nobody")") }
        }
        expect(tried.allSatisfy { $0 > 1 } && wrong.isEmpty, "\(tried[0]) bodies, \(tried[1]) label ends and \(tried[2]) overlaps show the right card \(wrong)")
        wrong = []
        var gaps = 0
        for l in labels {
            for p in [CGPoint(x: l.rect.minX - 2, y: l.rect.midY), CGPoint(x: l.rect.midX, y: l.rect.minY - 2)] where inside.contains(p) {
                await move(p)
                if top(p) == nil { gaps += 1 }
                if await !soon({ await shown() == top(p) ?? "" }) { wrong.append("\(p): \(await shown())") }
            }
        }
        expect(gaps > 5 && wrong.isEmpty, "\(gaps) empty places just beside labels show nothing \(wrong)")

        func foot(_ r: CGRect) -> CGPoint { CGPoint(x: r.midX, y: r.maxY - 8) }
        guard let one = now().prefix(12).first(where: { top(foot($0.rect)) == $0.key && inside.contains($0.rect) }),
              let empty = stride(from: inside.minX, to: inside.maxX, by: 20).map({ CGPoint(x: $0, y: inside.maxY - 2) }).first(where: { top($0) == nil }) else { throw Failure("nobody to point at") }
        let spot = foot(one.rect)
        await move(spot)
        _ = await soon { await shown() == one.key }
        let hand = await js("officeEl.style.cursor")
        await move(empty)
        _ = await soon { await shown() == "" }
        let arrow = await js("officeEl.style.cursor"), away = await shown()
        expect(hand == "pointer" && arrow == "default" && away == "", "a hand over a person, an arrow and no card elsewhere")
        await move(spot)
        mouse(.rightMouseDown, spot)
        mouse(.rightMouseUp, spot)
        await wait(0.4)
        let right = await js("tip.classList.contains('pinned')")
        expect(right == "0", "the right button does not pin anyone")
        await click(spot)
        _ = await soon { await js("office.holdKey") == one.key }
        await move(empty)
        let kept = await shown(), pinned = await js("tip.classList.contains('pinned')"), told = await js("office.holdKey")
        expect(kept == one.key && pinned == "1" && told == one.key, "a click pins the card, moving off keeps it")

        // Closing takes two presses on the card. Nothing is really closed:
        // the page's requests end here.
        _ = await js("""
        {window.__posts=[];const real=window.fetch;window.fetch=(u,o)=>o&&o.method==='POST'?(__posts.push(String(u)),Promise.resolve(new Response(JSON.stringify({ok:false,reason:'test'}),{headers:{'content-type':'application/json'}}))):real(u,o);
        const data=onData;onData=(d)=>{d.sessions.forEach((s)=>{s.closable=true});data(d)};state.data.sessions.forEach((s)=>{s.closable=true});refreshTip()};0
        """)
        // The card is rebuilt every second; a press that spans a rebuild is no
        // click, in the browser's office too. Press again then.
        func pressClose(_ phase: String) async throws {
            for _ in 0..<3 {
                let b = await numbers("(()=>{const r=tip.querySelector('[data-close]').getBoundingClientRect();return [r.left+r.width/2,r.top+r.height/2].join()})()")
                guard b.count == 2 else { throw Failure("no close button") }
                await click(CGPoint(x: b[0], y: b[1]))
                if await soon({ await js("closing.get(tipKey)?.phase") == phase }) { return }
            }
        }
        try await pressClose("armed")
        let armed = await js("closing.get(tipKey)?.phase"), posts = await js("__posts.length"), behind = await shown()
        expect(armed == "armed" && posts == "0" && behind == one.key, "the first press on Close only arms it, and stops at the card")
        await wait(6)
        let later = await js("closing.get(tipKey)?.phase??'none'")
        expect(later == "none", "it disarms by itself (\(later))")
        // Presses lost to rebuilds may take longer than it stays armed.
        for _ in 0..<3 where await js("closing.get(tipKey)?.phase") != "failed" {
            try await pressClose("armed")
            try await pressClose("failed")
        }
        let asked = await js("__posts.join()"), result = await js("closing.get(tipKey)?.phase")
        expect(!asked.isEmpty && !asked.contains(",") && result == "failed", "two presses ask once (\(asked): \(result))")

        // Escape closes one thing at a time.
        let escape = "document.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape'}));0", focused = "document.body.classList.contains('focus')"
        _ = await js("setFocus(true);0")
        await wait(0.8)
        let b2 = await rect()
        if await shown() == "", let r = host.hitAreas().first(where: { $0.key == one.key })?.rect { await click(foot(r.offsetBy(dx: b2.minX, dy: b2.minY))) }
        let before = await shown()
        _ = await js(escape)
        let gone = await shown(), still = await js(focused)
        _ = await js(escape)
        let after = await js(focused)
        expect(before != "" && gone == "" && still == "1" && after == "0", "Escape closes the card, then office only")
        await wait(0.8)

        // Everybody walks; the one whose card is pinned stands still.
        host.testScript("{const o=__sim,s=o.step;o.step=function(dt){for(const p of this.people.values())if(!p.path.length)p.path=[{x:p.x+(p.back?-2:2),y:p.y}],p.back=!p.back;s.call(this,dt)}}")
        await wait(1)
        func bodiesNow() -> [String: CGRect] { Dictionary(host.hitAreas().prefix(12).map { ($0.key, $0.rect) }) { a, _ in a } }
        let b3 = await rect()
        var held = ""
        for _ in 0..<20 where held.contains(":") == false {
            guard let r = bodiesNow()[one.key]?.offsetBy(dx: b3.minX, dy: b3.minY) else { break }
            // Aim and press at once: they are walking.
            mouse(.mouseMoved, foot(r))
            mouse(.leftMouseDown, foot(r))
            mouse(.leftMouseUp, foot(r))
            await wait(0.3)
            held = await js("office.holdKey")
        }
        let from = bodiesNow()
        await wait(0.8)
        let to = bodiesNow()
        let walked = Set(from.filter { a in to[a.key].map { hypot(a.value.midX - $0.midX, a.value.maxY - $0.maxY) > 3 } ?? true }.keys)
        expect(held.contains(":") && !walked.contains(held) && walked.count > 6, "\(walked.count) people walk on, \(held) stays while pinned")
        expect(host.report()?.failure == nil && NSApp.keyWindow == nil && !NSApp.isActive, "nothing failed, nothing took the focus")
        if bad > 0 { throw Failure("\(bad) checks failed") }
        print("all good")
    }
}
