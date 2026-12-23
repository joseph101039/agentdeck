import AppKit
import simd
import Metal
import QuartzCore
import SceneKit

/// The office drawn by the app: runs office.js for the rules, SceneKit for
/// the room, one layer per person for the labels. Everything happens on its
/// own serial queue; messages may come from any thread.
public final class NativeOffice: @unchecked Sendable {
    public enum Event: Sendable {
        /// The first picture is on screen.
        case ready
        /// Nothing will be drawn any more; show the browser office instead.
        case failed(String)
        /// The person under the pointer, or nil. `at` is in page points.
        case hover(String?, at: CGPoint, click: Bool)
    }
    public enum Pointer: String, Sendable { case down, move, up, cancel, leave }
    /// What to report when someone asks why the office looks as it does.
    public struct Report: Sendable {
        public var room = "", people = 0, frames = 0, skipped = 0, labels = 0, seconds = 0.0, rate = 0.0
        public var failure: String?
    }

    /// Put this in a layer-hosting view placed over the page's office box.
    public let layer = CALayer()
    private let metal = CAMetalLayer(), tags = CALayer(), offDuty = CALayer()
    private let queue = DispatchQueue(label: "agentdeck.office", qos: .userInteractive, autoreleaseFrequency: .workItem)
    private let assetsAt: URL, officeAt: URL, onEvent: @Sendable (Event) -> Void

    // Everything below belongs to the queue.
    private var sim: OfficeSim?, scene: OfficeScene?, camera: OfficeCamera?
    private let text = CanvasText(), badges: OfficeBadges
    private let replay: LabelReplay
    private var timer: DispatchSourceTimer?, interval = 0.0
    private let pulse: Pulse
    private var size = CGSize.zero, origin = CGPoint.zero, scale: CGFloat = 2
    private var windowVisible = true, pageVisible = true, hasRoster = false, closed = false, announced = false
    private var roster: String?
    private var inFlight = 0, gpuErrors = 0
    /// How far the view still has to go: it follows a drag softly.
    private var orbit = SIMD2<Float>.zero, pan = SIMD2<Float>.zero
    private var last = 0.0, slowAt = -1.0, hotUntil = 0.0, dirty = true, playing = false, offDutyText = ""
    private struct Tag { let layer: CALayer; var boxes: [CGRect] = []; var top = 0.0 }
    private var tagOf: [Int: Tag] = [:]
    struct Hit { let id: Int; let rect: CGRect }
    private var hits: [Hit] = []
    private var hover: String?
    private struct Drag { var at: CGPoint; let start: CGPoint; let pans, clicks: Bool; var moved = false }
    private var drag: Drag?
    private var report = Report()

    /// `assets` holds the baked files, `office` the folder with public/.
    public init(assets: URL, office: URL, onEvent: @escaping @Sendable (Event) -> Void) {
        assetsAt = assets
        officeAt = office
        let once = Once(onEvent)
        self.onEvent = { once.pass($0) }
        pulse = Pulse { once.pass(.failed("no picture for \(Int(Pulse.patience)) seconds")) }
        let badges = OfficeBadges(folder: office)
        self.badges = badges
        replay = LabelReplay(text: text) { badges.image($0) }
        layer.masksToBounds = true
        metal.pixelFormat = .bgra8Unorm
        metal.isOpaque = true
        // The page's coordinates run down.
        tags.isGeometryFlipped = true
        offDuty.anchorPoint = .zero
        tags.addSublayer(offDuty)
        metal.presentsWithTransaction = true
        layer.addSublayer(metal)
        layer.addSublayer(tags)
        on { try $0.start() }
    }

    private func start() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw OfficeAssetError.missing("GPU") }
        metal.device = device
        let assets = try OfficeAssets(folder: assetsAt)
        try assets.check(office: officeAt)
        scene = try OfficeScene(assets: assets, device: device)
        let text = text, badges = badges
        sim = try OfficeSim(office: officeAt, width: { text.width($0, $1) }, hasImage: { badges.image($0) != nil })
    }

    private func on(_ work: @escaping @Sendable (NativeOffice) throws -> Void) {
        queue.async { [weak self] in
            guard let self, !self.closed else { return }
            do { try work(self) } catch { self.fail(error) }
        }
    }

    private func fail(_ error: any Error) {
        report.failure = "\(error)"
        stop()
        closed = true
        onEvent(.failed("\(error)"))
    }

    private func stop() {
        pulse.rest()
        timer?.cancel()
        timer = nil
        interval = 0
    }

    // MARK: - Messages

    /// `box` is the office's content box in page points.
    public func layout(_ box: CGRect, scale: CGFloat, background: CGColor, dark: Bool) {
        on { o in
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let bounds = CGRect(origin: .zero, size: box.size)
            o.metal.frame = bounds
            o.tags.frame = bounds
            o.metal.contentsScale = scale
            if box.width >= 1, box.height >= 1 { o.metal.drawableSize = CGSize(width: (box.width * scale).rounded(), height: (box.height * scale).rounded()) }
            CATransaction.commit()
            o.origin = box.origin
            if o.size != box.size {
                o.size = box.size
                o.camera?.fit(box.size)
                try o.sim?.resize(box.size)
            }
            if o.scale != scale {
                o.scale = scale
                o.forgetTags()
            }
            o.scene?.setBackground(background)
            try o.sim?.setDark(dark)
            // An empty team hides the box without a word about visibility.
            guard box.width >= 1, box.height >= 1 else { return o.stop() }
            o.wake(0)
        }
    }

    public func sessions(_ json: String) {
        on { o in
            o.roster = json
            o.hasRoster = true
            o.wake(300)
        }
    }

    public func options(showAgent: Bool, offDuty: String) {
        on { o in
            try o.sim?.setOptions(showAgent: showAgent, offDuty: offDuty)
            o.wake(0)
        }
    }

    /// Someone whose details are pinned stays where they are.
    public func hold(_ key: String?) {
        on { o in
            try o.sim?.setHold(key)
            o.wake(0)
        }
    }

    public func setVisible(window: Bool? = nil, page: Bool? = nil) {
        on { o in
            if let window { o.windowVisible = window }
            if let page { o.pageVisible = page }
            guard o.windowVisible, o.pageVisible else { return o.stop() }
            // Time spent hidden is not replayed.
            o.last = 0
            o.wake(500)
        }
    }

    /// `clicks`: the main button, which picks people; the others only turn the view.
    public func pointer(_ kind: Pointer, at page: CGPoint, pans: Bool = false, clicks: Bool = true) {
        on { o in
            let p = CGPoint(x: page.x - o.origin.x, y: page.y - o.origin.y)
            switch kind {
            case .down:
                o.drag = Drag(at: p, start: p, pans: pans, clicks: clicks)
            case .move:
                guard var d = o.drag else { try o.point(at: o.hit(p), page, click: false); break }
                if !d.moved, hypot(p.x - d.start.x, p.y - d.start.y) > 4 {
                    d.moved = true
                    try o.point(at: nil, page, click: false)
                }
                if d.moved {
                    let by = SIMD2(Float(p.x - d.at.x), Float(p.y - d.at.y))
                    if d.pans { o.pan += by } else { o.orbit += by }
                    d.at = p
                }
                o.drag = d
            case .up:
                let click = o.drag.map { !$0.moved && $0.clicks } ?? false
                o.drag = nil
                if click { try o.point(at: o.hit(p), page, click: true) }
            case .cancel, .leave:
                if kind == .cancel { o.drag = nil }
                if o.drag == nil { try o.point(at: nil, page, click: false) }
            }
            o.wake(1000)
        }
    }

    public func wheel(at page: CGPoint, by dy: Double) {
        on { o in
            o.camera?.zoom(by: Float(pow(0.95, dy * 0.01)), at: CGPoint(x: page.x - o.origin.x, y: page.y - o.origin.y))
            o.wake(1000)
        }
    }

    public func close() {
        queue.async { [self] in
            stop()
            closed = true
        }
    }

    public func currentReport() -> Report {
        queue.sync {
            var r = report
            r.rate = interval > 0 ? 1 / interval : 0
            return r
        }
    }

    private func hit(_ p: CGPoint) -> String? { hits.last { $0.rect.contains(p) }.flatMap { sim?.key($0.id) } }

    /// The office is told before the page: whom you point at stops walking
    /// and shows their full name.
    private func point(at key: String?, _ page: CGPoint, click: Bool) throws {
        guard key != hover || click else { return }
        hover = key
        try sim?.setHover(key)
        onEvent(.hover(key, at: page, click: click))
    }

    // MARK: - Clock

    private func wake(_ ms: Double) {
        guard !closed, windowVisible, pageVisible, hasRoster, size.width >= 1, size.height >= 1 else { return }
        dirty = true
        hotUntil = max(hotUntil, CACurrentMediaTime() + ms / 1000)
        run(hot: true)
    }

    /// 30 pictures a second while something moves, 5 otherwise.
    private func run(hot: Bool) {
        let want = hot ? 1.0 / 30 : 0.2
        guard want != interval else { return }
        if interval == 0 { pulse.expect() }
        interval = want
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + (hot ? 0 : want), repeating: want, leeway: .milliseconds(hot ? 2 : 20))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    private func tick() {
        guard !closed else { return }
        do {
            // A slow GPU skips pictures rather than making the queue wait.
            guard inFlight < 2 else { report.skipped += 1; return }
            guard let drawable = metal.nextDrawable() else { report.skipped += 1; return }
            let now = CACurrentMediaTime(), dt = last == 0 ? 0 : min(0.25, now - last)
            last = now
            let hot = try frame(now: now, wall: Date().timeIntervalSince1970 * 1000, dt: dt, into: drawable.texture, present: drawable)
            report.frames += 1
            report.seconds += CACurrentMediaTime() - now
            run(hot: hot || now < hotUntil)
        } catch { fail(error) }
    }

    /// One step of the office and its picture. True while something moves.
    private func frame(now: Double, wall: Double, dt: Double, into texture: MTLTexture, present: CAMetalDrawable?) throws -> Bool {
        guard let sim, let scene else { return false }
        // Only the newest list counts: nobody comes and goes while hidden.
        if let roster {
            self.roster = nil
            try sim.setSessions(roster, wall: wall)
        }
        let state = try sim.advance(now: now * 1000, wall: wall, dt: dt)
        SCNTransaction.begin()
        SCNTransaction.disableActions = true
        var changing = true
        defer { if changing { SCNTransaction.commit() } }
        if scene.room?.info.code != state.room {
            let old = scene.room?.info
            try scene.enter(state.room)
            // The view starts over with a new floor, not with new colours.
            if let new = scene.room?.info, camera == nil || old?.pods != new.pods { camera = OfficeCamera(W: new.W, D: new.D, size: size) }
            dirty = true
            playing = true // a room seen before may have kept its ball
            report.room = scene.room?.info.file ?? ""
        }
        let gliding = orbit != .zero || pan != .zero
        if gliding {
            let k = Float(1 - exp(-dt * 6))
            camera?.orbit(dx: orbit.x * k, dy: orbit.y * k)
            camera?.pan(dx: pan.x * k, dy: pan.y * k)
            orbit *= 1 - k
            pan *= 1 - k
            if simd_length(orbit) + simd_length(pan) < 0.1 { (orbit, pan) = (.zero, .zero) }
        }
        guard let camera else { return false }
        let heads = try scene.place(state.people, dt: dt)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if dirty || now - slowAt >= 0.198 {
            slowAt = now
            dirty = false
            scene.set(try sim.fixtures(wall: wall))
            try drawTags(sim)
            try drawOffDuty(state.offDuty, dark: scene.room?.info.dark ?? false)
        }
        if state.hot || playing {
            let g = try sim.games()
            playing = g.ball != nil || g.rods != nil
            scene.set(g)
        }
        placeTags(state.people, heads, camera)
        scene.look(camera)
        // Before drawing, or the picture still shows everyone a step behind.
        SCNTransaction.commit()
        changing = false
        try scene.draw(into: texture, at: now, present: present) { [weak self] error in
            guard let self else { return }
            self.queue.async { self.drawn(error) }
        }
        inFlight += 1
        report.people = state.people.count
        return state.hot || gliding
    }

    /// The page may drop its loader once a picture is really there; a GPU
    /// that keeps failing hands the office back to the page.
    private func drawn(_ error: (any Error)?) {
        inFlight -= 1
        guard !closed else { return }
        guard let error else {
            gpuErrors = 0
            pulse.beat()
            if !announced { announced = true; onEvent(.ready) }
            return
        }
        gpuErrors += 1
        if gpuErrors == 3 { fail(error) }
    }

    // MARK: - Labels

    private func forgetTags() {
        for t in tagOf.values { t.layer.removeFromSuperlayer() }
        tagOf = [:]
        offDutyText = ""
    }

    private func drawTags(_ sim: OfficeSim) throws {
        for (label, ops) in try sim.labels(all: tagOf.isEmpty) {
            guard let id = sim.id(label.key) else { continue }
            var t = tagOf[id] ?? {
                let l = CALayer()
                l.anchorPoint = CGPoint(x: LabelReplay.head.x / LabelReplay.size.width, y: LabelReplay.head.y / LabelReplay.size.height)
                l.bounds = CGRect(origin: .zero, size: LabelReplay.size)
                l.contentsScale = scale
                tags.addSublayer(l)
                return Tag(layer: l)
            }()
            t.layer.contents = try replay.picture(ops, scale: scale)
            t.boxes = label.boxes.map { CGRect(x: $0.x0, y: $0.y0, width: $0.x1 - $0.x0, height: $0.y1 - $0.y0) }
            t.top = label.y0
            tagOf[id] = t
            report.labels += 1
        }
    }

    private func drawOffDuty(_ text: String, dark: Bool) throws {
        let key = "\(text)|\(dark)"
        guard key != offDutyText else { return }
        offDutyText = key
        let box = CGSize(width: 240, height: 20)
        offDuty.bounds = CGRect(origin: .zero, size: box)
        offDuty.contentsScale = scale
        offDuty.contents = text.isEmpty ? nil : try replay.picture([
            ["=", "font", "600 11px sans-serif"], ["=", "fillStyle", dark ? "#ecebe6" : "#1c1c1a"], ["=", "globalAlpha", 0.65], ["fillText", text, 0, 0],
        ], scale: scale, size: box, origin: CGPoint(x: 0, y: 14))
    }

    /// Moves the labels and publishes the hit areas for exactly this picture.
    private func placeTags(_ people: [OfficeSim.Person], _ heads: [SIMD3<Float>], _ camera: OfficeCamera) {
        let here = Set(people.map(\.id)), inverse = camera.matrix.inverse
        for (id, t) in tagOf where !here.contains(id) {
            t.layer.removeFromSuperlayer()
            tagOf[id] = nil
        }
        let at = CGPoint(x: 12, y: size.height - 12 - 14)
        if offDuty.position != at { offDuty.position = at }
        // As in the browser: bodies by who came first, labels by depth.
        var bodies = [Hit?](repeating: nil, count: people.count), labels: [Hit] = []
        for (i, v) in heads.map({ camera.project($0, inverse) }).enumerated().sorted(by: { $0.element.z < $1.element.z }) {
            let p = people[i]
            guard let t = tagOf[p.id] else { continue }
            let x = CGFloat(v.x), y = CGFloat(v.y), foot = CGFloat(camera.project([p.x, 0, p.y], inverse).y)
            let snapped = CGPoint(x: (x * scale).rounded() / scale, y: (y * scale).rounded() / scale)
            if t.layer.position != snapped { t.layer.position = snapped }
            if t.layer.zPosition != CGFloat(v.z) { t.layer.zPosition = CGFloat(v.z) }
            let top = min(y - 24, y + t.top)
            bodies[i] = Hit(id: p.id, rect: CGRect(x: x - 18, y: top, width: 36, height: foot + 4 - top))
            for b in t.boxes { labels.append(Hit(id: p.id, rect: b.offsetBy(dx: x, dy: y))) }
        }
        hits = bodies.compactMap { $0 } + labels
    }

    // MARK: - Tests

    func ask(_ s: String) throws -> String { try queue.sync { try sim?.evaluate(s) ?? "" } }

    /// Draws one picture without a window or a clock, at a chosen time.
    @_spi(Testing) public func still(now: Double, wall: Double, dt: Double, into texture: MTLTexture) throws -> Bool {
        try queue.sync {
            if closed { throw OfficeSim.Failure(description: report.failure ?? "closed") }
            return try autoreleasepool { try frame(now: now, wall: wall, dt: dt, into: texture, present: nil) }
        }
    }

    func view() -> [Float] { queue.sync { camera.map { [$0.azimuth, $0.polar, $0.zoom, $0.target.x, $0.target.y, $0.target.z] } ?? [] } }
    func hitAreas() -> [(key: String, rect: CGRect)] { queue.sync { hits.map { (sim?.key($0.id) ?? "", $0.rect) } } }
    /// What the line in the corner says about people without a place.
    func notShown() -> String { queue.sync { String(offDutyText.split(separator: "|", omittingEmptySubsequences: false).first ?? "") } }
    /// What is there right now: label layers, things in the scene, pictures
    /// the GPU has not finished.
    @_spi(Testing) public func contents() -> (labels: Int, nodes: Int, waiting: Int) {
        queue.sync { ((tags.sublayers?.count ?? 1) - 1, scene?.things ?? 0, inFlight) }
    }
    @_spi(Testing) public func settle() { queue.sync {} }
}

/// Nothing after a failure: the page has moved on by then.
private final class Once: @unchecked Sendable {
    private let lock = NSLock(), then: @Sendable (NativeOffice.Event) -> Void
    private var over = false
    init(_ then: @escaping @Sendable (NativeOffice.Event) -> Void) { self.then = then }
    func pass(_ e: NativeOffice.Event) {
        let go = lock.withLock {
            defer { if case .failed = e { over = true } }
            return !over
        }
        if go { then(e) }
    }
}

/// Notices when pictures stop coming although they should. Kept off the
/// drawing queue, which is what may be stuck.
final class Pulse: @unchecked Sendable {
    static let patience = 5.0
    private let lock = NSLock(), patience: Double, stuck: @Sendable () -> Void
    private var since: Double?, timer: DispatchSourceTimer?
    init(patience: Double = Pulse.patience, stuck: @escaping @Sendable () -> Void) {
        self.patience = patience
        self.stuck = stuck
    }
    deinit { timer?.cancel() }

    /// The clock stands still while the Mac sleeps.
    func beat() { lock.withLock { if since != nil { since = CACurrentMediaTime() } } }
    func rest() {
        lock.withLock {
            since = nil
            timer?.cancel()
            timer = nil
        }
    }
    func expect() {
        lock.withLock {
            since = CACurrentMediaTime()
            guard timer == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
            t.schedule(deadline: .now() + patience / 5, repeating: patience / 5, leeway: .milliseconds(200))
            t.setEventHandler { [weak self] in self?.look() }
            t.resume()
            timer = t
        }
    }
    private func look() {
        let late = lock.withLock { since.map { CACurrentMediaTime() - $0 > patience } ?? false }
        guard late else { return }
        rest()
        stuck()
    }
}
