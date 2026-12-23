import AppKit
@_spi(Testing) import OfficeRender

///   soak <assets dir> <office dir> [simulated minutes]
/// The office without a window, as fast as it goes: people come and go, the
/// room changes with them, and nothing may pile up. Then the office itself
/// comes and goes, as when switching to 2D and back.
func soak(assets: URL, office folder: URL, minutes: Double) throws {
    final class Failed: @unchecked Sendable {
        private let lock = NSLock()
        private var text: String?, count = 0
        var ready: Int { get { lock.withLock { count } } set { lock.withLock { count = newValue } } }
        var why: String? { get { lock.withLock { text } } set { lock.withLock { text = newValue } } }
    }
    let failed = Failed(), size = CGSize(width: 900, height: 600)
    let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 900, height: 600, mipmapped: false)
    d.usage = [.renderTarget, .shaderRead]
    guard let texture = MTLCreateSystemDefaultDevice()?.makeTexture(descriptor: d) else { throw Failure("no GPU") }
    func open() -> NativeOffice {
        let o = NativeOffice(assets: assets, office: folder) {
            if case .failed(let why) = $0 { failed.why = why }
            if case .ready = $0 { failed.ready += 1 }
        }
        o.setVisible(window: false)
        o.layout(CGRect(origin: .zero, size: size), scale: 1, background: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1), dark: false)
        return o
    }
    let office = open()

    var bad = 0
    func expect(_ ok: Bool, _ what: String) { if !ok { print("FAIL", what); bad += 1 } }
    func megabytes() -> Double {
        var i = task_vm_info_data_t(), n = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / 4)
        let got = withUnsafeMutablePointer(to: &i) { p in p.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &n) } }
        return got == KERN_SUCCESS ? Double(i.phys_footprint) / 1_048_576 : .infinity
    }
    func finish(_ o: NativeOffice, leaving: Int) throws {
        let t = Date()
        while o.contents().waiting > leaving {
            if -t.timeIntervalSinceNow > 5 { throw Failure("the GPU does not finish") }
            usleep(200)
        }
    }
    /// Ids go on counting, so everyone is new each time around.
    func roster(_ working: Int, idle: Int, from first: Int) -> String {
        let all = (0..<working + idle).map { i -> [String: Any] in
            ["key": "claude:\(first + i)", "agent": "claude", "status": i < working ? ["tool", "thinking", "typing"][(first + i) % 3] : "done", "label": "工作 \(first + i)", "delegatingText": "", "startedAt": i, "lastEventAt": 0]
        }
        return String(decoding: (try? JSONSerialization.data(withJSONObject: all)) ?? Data(), as: UTF8.self)
    }

    // At work, and the pairs of desk rows that takes.
    let teams = [(6, 2), (20, 6), (5, 2), (24, 7), (0, 2), (6, 2)], began = Date()
    var now = 1000.0, warm = 0.0, peak = 0.0, steps = 0, turn = 0
    let total = Int(minutes * 60 * 30), change = 30 * 20
    while steps < total {
        let (working, pods) = teams[turn % teams.count], dark = turn / teams.count % 2 == 1
        if turn % teams.count == 0 { office.layout(CGRect(origin: .zero, size: size), scale: 1, background: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1), dark: dark) }
        office.sessions(roster(working, idle: 3, from: turn * 7))
        for _ in 0..<change {
            now += 1.0 / 30
            _ = try office.still(now: now, wall: 1.7e12 + now * 1000, dt: 1.0 / 30, into: texture)
            try finish(office, leaving: 1)
            CATransaction.flush() // no run loop here to let go of old labels
            steps += 1
        }
        let r = office.currentReport(), c = office.contents()
        expect(r.room == "room-\(pods)-\(dark ? "dark" : "light")", "\(working) at work: \(r.room)")
        // A camera, a room and its lights; a body and what it holds for each.
        expect(c.labels == r.people && c.nodes == 3 + 2 * r.people, "\(r.people) people, \(c.labels) labels, \(c.nodes) things in the scene")
        expect(r.people >= working && r.people <= working + 3 + 2, "\(working) at work, \(r.people) in the room")
        turn += 1
        let mb = megabytes(), minute = Double(steps) / 1800
        if warm == 0, minute >= min(10, minutes / 6) { warm = mb }
        if warm > 0 { peak = max(peak, mb) }
        if turn % 30 == 0 { print(String(format: "%.0f min: %.0f MB, %@, %d people, %d changes of team, %.0fs real", minute, mb, r.room, r.people, turn, -began.timeIntervalSinceNow)) }
        if let why = failed.why { throw Failure("the office failed: \(why)") }
    }
    let end = megabytes()
    expect(peak <= warm * 1.1, "memory grew")
    print(String(format: "%d pictures, %d changes of team; %.0f MB warm, %.0f MB at most, %.0f MB at the end (%+.1f%%)", steps, turn, warm, peak, end, (end / warm - 1) * 100))

    var first = 0.0, most = 0.0
    failed.ready = 0
    for i in 1...40 {
        try autoreleasepool {
            let o = open()
            o.sessions(roster(12, idle: 3, from: 0))
            for k in 0..<30 { _ = try o.still(now: now + Double(k) / 30, wall: 1.7e12, dt: 1.0 / 30, into: texture) }
            try finish(o, leaving: 0)
            o.close()
            o.settle()
        }
        CATransaction.flush()
        usleep(50_000)
        if i == 10 { first = megabytes() }
        if i > 10 { most = max(most, megabytes()) }
    }
    let last = megabytes()
    expect(failed.ready == 40, "\(failed.ready) of 40 offices showed a picture")
    expect(most <= first * 1.1, "opening and closing it piles up")
    print(String(format: "opened and closed 40 times: %.0f MB after ten, %.0f MB after all (%+.1f%%)", first, last, (last / first - 1) * 100))
    if let why = failed.why { throw Failure("the office failed: \(why)") }
    if bad > 0 { throw Failure("\(bad) checks failed") }
    print("all good")
}
