import AppKit
import Foundation
import Metal
import simd
import Testing
@_spi(Testing) @testable import OfficeRender

private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
private let assetsAt = root.appendingPathComponent("Resources/native-office")
/// The web office's repo next to this one. A checkout without it (CI) skips
/// the tests that run its code.
private let officeAt = root.appendingPathComponent("../whatsmyagentdoing").standardizedFileURL
private let haveOffice = FileManager.default.fileExists(atPath: officeAt.appendingPathComponent("public/office-native-sim.js").path)
private let haveNode = haveOffice && FileManager.default.isExecutableFile(atPath: node)
private let node = ProcessInfo.processInfo.environment["AGENTDECK_NODE"] ?? "/opt/homebrew/bin/node"
private let haveGPU = haveOffice && MTLCreateSystemDefaultDevice() != nil

private func makeSim() throws -> OfficeSim { try OfficeSim(office: officeAt, width: { s, _ in Double(s.utf16.count) * 7 }, hasImage: { _ in true }) }

private func roster(_ working: Int, idle: Int = 0) -> String {
    let all = (0..<working + idle).map { i -> [String: Any] in
        ["key": "claude:\(i)", "agent": "claude", "status": i < working ? "tool" : "done", "label": "工作 \(i)", "delegatingText": "", "startedAt": i, "lastEventAt": 0]
    }
    return String(decoding: try! JSONSerialization.data(withJSONObject: all), as: UTF8.self)
}

private final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [NativeOffice.Event] = []
    func add(_ e: NativeOffice.Event) { lock.withLock { list.append(e) } }
    var failure: String? { lock.withLock { list.compactMap { if case .failed(let why) = $0 { why } else { nil } }.first } }
}

@Suite struct OfficeRenderTests {
    /// The whole shared story, frame by frame, as text both engines print.
    private static let story = #"""
    (() => {
      const S = OfficeScenario, sim = new NativeSim(__element(), { label: S.label }), out = [];
      sim.delegatingLabel = S.delegatingLabel;
      Math.random = S.random(S.SEED);
      let r = 0, m = 0;
      for (let i = 0; i < S.SECONDS * S.FPS; i++) {
        const at = i / S.FPS;
        __now = at * 1000; __wall = S.START + __now;
        if (at === 150) __setDark(true);
        while (r < S.rosters.length && S.rosters[r][0] <= at) sim.update(S.rosters[r++][1]);
        while (m < S.mouse.length && S.mouse[m][0] <= at) Object.assign(sim, S.mouse[m++][1]);
        out.push([sim.advance(__now, 0.1), sim.games()]);
        if (i % 10 === 0) out.push([sim.fixtures(__wall), sim.labels(false)]);
      }
      return JSON.stringify(out);
    })()
    """#

    @Test(.enabled(if: haveNode)) func theAppRunsTheOfficeAsNodeDoes() throws {
        let scenario = try String(contentsOf: officeAt.appendingPathComponent("scripts/office-scenario.js"), encoding: .utf8)
        let here = try makeSim()
        _ = try here.evaluate(scenario)
        let mine = try here.evaluate(Self.story)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("office-story-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try OfficeSim.shim.write(to: dir.appendingPathComponent("shim.js"), atomically: true, encoding: .utf8)
        try Self.story.write(to: dir.appendingPathComponent("story.js"), atomically: true, encoding: .utf8)
        let run = Process(), pipe = Pipe()
        run.executableURL = URL(fileURLWithPath: node)
        run.arguments = ["-e", """
        const fs = require('fs'), vm = require('vm'), [dir, office] = process.argv.slice(1);
        const box = vm.createContext({ __measure: (f, t) => t.length * 7, __image: () => true });
        for (const f of [dir + '/shim.js', office + '/public/office.js', office + '/public/office-native-sim.js', office + '/scripts/office-scenario.js']) vm.runInContext(fs.readFileSync(f, 'utf8'), box);
        fs.writeSync(1, '');
        fs.writeFileSync(dir + '/out.json', vm.runInContext(fs.readFileSync(dir + '/story.js', 'utf8'), box));
        """, dir.path, officeAt.path]
        run.standardError = pipe
        try run.run()
        run.waitUntilExit()
        try #require(run.terminationStatus == 0, "\(String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))")
        let a = try JSONSerialization.jsonObject(with: Data(mine.utf8)), b = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("out.json")))
        var seen = 0
        #expect(Self.difference(a, b, "", &seen) == nil)
        #expect(seen > 100_000)
    }

    /// Sines may differ in the last bit between the engines; nothing else may.
    private static func difference(_ a: Any, _ b: Any, _ path: String, _ seen: inout Int) -> String? {
        switch (a, b) {
        case (let a as [Any], let b as [Any]):
            guard a.count == b.count else { return "\(path): \(a.count) and \(b.count) items" }
            for (i, (x, y)) in zip(a, b).enumerated() { if let d = difference(x, y, "\(path)/\(i)", &seen) { return d } }
        case (let a as [String: Any], let b as [String: Any]):
            guard Set(a.keys) == Set(b.keys) else { return "\(path): keys" }
            for (k, x) in a { if let d = difference(x, b[k]!, "\(path)/\(k)", &seen) { return d } }
        case (let a as NSNumber, let b as NSNumber):
            seen += 1
            return abs(a.doubleValue - b.doubleValue) < 1e-9 ? nil : "\(path): \(a) and \(b)"
        default:
            seen += 1
            return (a as? NSObject) == (b as? NSObject) ? nil : "\(path): \(a) and \(b)"
        }
        return nil
    }

    @Test(.enabled(if: haveOffice)) func everyFloorPlanHasItsBakedRoom() throws {
        let sim = try makeSim(), assets = try OfficeAssets(folder: assetsAt)
        for room in assets.manifest.rooms {
            let got = try sim.evaluate("(() => { const p = __sim.buildPlan(\(room.pods * 4 - 2)); return [NativeSim.planCode(p, \(room.dark)), p.desks.length, p.pois.length].join() })()")
            #expect(got == "\(room.code),\(room.desks.count),\(room.pois.count)")
        }
        #expect(assets.manifest.rooms.count == 14)
    }

    /// Bodies are handed on, and nothing of the last person may show.
    @Test(.enabled(if: haveGPU)) func aUsedBodyMovesLikeANewOne() throws {
        let assets = try OfficeAssets(folder: assetsAt)
        let used = try assets.body(look: 0, small: true), new = try assets.body(look: 0)
        used.play("walk")
        for _ in 0..<20 { used.advance(0.05) }
        used.play("sit")
        used.advance(0.1)
        used.hold("idle")
        used.start(small: false)
        func pose(_ b: OfficeBody) -> [simd_float4x4] {
            var all: [simd_float4x4] = []
            b.node.enumerateHierarchy { n, _ in all.append(n.simdTransform) }
            return all
        }
        #expect(pose(used) == pose(new))
        used.small = true
        #expect(pose(used) != pose(new))
        used.small = false
        for clip in ["idle", "walk", "sit"] {
            for b in [used, new] { b.play(clip) }
            for _ in 0..<4 {
                for b in [used, new] { b.advance(0.1) }
                #expect(pose(used) == pose(new), "\(clip)")
            }
        }
    }

    @Test func stuckPicturesAreNoticed() async throws {
        let calls = Events(), p = Pulse(patience: 0.3) { calls.add(.failed("stuck")) }
        p.expect()
        for _ in 0..<8 { try await Task.sleep(for: .milliseconds(80)); p.beat() }
        #expect(calls.failure == nil, "they keep coming")
        p.rest()
        try await Task.sleep(for: .milliseconds(500))
        #expect(calls.failure == nil, "none are due")
        p.expect()
        try await Task.sleep(for: .milliseconds(700))
        #expect(calls.failure == "stuck")
    }

    /// The app scales these by the blink, so a dark one would never light up.
    @Test(.enabled(if: haveGPU)) func rackLightsAreBakedLit() throws {
        let assets = try OfficeAssets(folder: assetsAt)
        for r in assets.manifest.rooms {
            for m in try assets.room(r.code).leds {
                let any = try #require(m.emission.contents) as AnyObject
                let c = CFGetTypeID(any) == CGColor.typeID ? NSColor(cgColor: any as! CGColor) : any as? NSColor
                #expect(try #require(c?.usingColorSpace(.sRGB)).greenComponent > 0.5, "\(r.code)")
            }
        }
    }

    @Test(.enabled(if: haveOffice)) func theBakedFilesBelongToThisOffice() throws {
        let sources = try OfficeAssets(folder: assetsAt).manifest.sources
        for f in ["public/office.js", "public/office-native-sim.js"] { #expect(try OfficeAssets.hash(officeAt.appendingPathComponent(f)) == sources[f], "\(f) changed: run scripts/bake-office.sh") }
    }

    private struct Studio {
        let office: NativeOffice, events = Events(), texture: MTLTexture
        let clock = Clock()
        final class Clock: @unchecked Sendable { var now = 1000.0 }
        init(assets: URL = assetsAt, size: CGSize = CGSize(width: 900, height: 600), scale: CGFloat = 1) throws {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: Int(size.width * scale), height: Int(size.height * scale), mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]
            d.storageMode = .shared
            texture = try #require(MTLCreateSystemDefaultDevice()?.makeTexture(descriptor: d))
            office = NativeOffice(assets: assets, office: officeAt) { [events] in events.add($0) }
            // Hidden, so only the test moves the clock.
            office.setVisible(window: false)
            office.layout(CGRect(origin: CGPoint(x: 10, y: 50), size: size), scale: scale, background: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1), dark: false)
        }
        func pixels() throws -> [UInt8] {
            let t = Date()
            while office.contents().waiting > 0 {
                try #require(-t.timeIntervalSinceNow < 5)
                usleep(200)
            }
            let w = texture.width, h = texture.height
            var bytes = [UInt8](repeating: 0, count: w * h * 4)
            texture.getBytes(&bytes, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
            return bytes
        }
        /// How far the colours are from a picture of the browser's, 0…255:
        /// half of them are closer than the first number, 9 in 10 than the second.
        /// `block` averages that many pixels each way first: a tiny picture is
        /// mostly edges, which the two smooth differently.
        func difference(_ file: URL, block: Int = 1) throws -> (half: Int, most: Int, worst: Int) {
            let w = texture.width, h = texture.height, mine = try pixels()
            var theirs = [UInt8](repeating: 0, count: w * h * 4), counts = [Int](repeating: 0, count: 256), total = 0
            let picture = try #require(NSBitmapImageRep(data: Data(contentsOf: file))?.cgImage)
            try #require(picture.width == w && picture.height == h)
            let c = CGContext(data: &theirs, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            try #require(c).draw(picture, in: CGRect(x: 0, y: 0, width: w, height: h))
            for y in stride(from: 0, through: h - block, by: block) {
                for x in stride(from: 0, through: w - block, by: block) {
                    var sum = [0, 0, 0], empty = true
                    for j in 0..<block {
                        for i in 0..<block {
                            let p = ((y + j) * w + x + i) * 4
                            for k in 0..<3 {
                                sum[k] += Int(mine[p + k]) - Int(theirs[p + k])
                                // Empty floor around the room would only flatter the result.
                                if mine[p + k] != mine[k] || theirs[p + k] != theirs[k] { empty = false }
                            }
                        }
                    }
                    if empty { continue }
                    for k in 0..<3 { counts[abs(sum[k]) / (block * block)] += 1 }
                    total += 3
                }
            }
            func below(_ part: Double) -> Int {
                var n = 0
                return counts.firstIndex { n += $0; return Double(n) >= part * Double(total) } ?? 255
            }
            try #require(total > 0)
            // A wrong colour somewhere small, such as the glass, hides among
            // the rest: also the worst patch, on average over it.
            let side = 20 * w / 900
            var worst = 0
            for y in stride(from: 0, through: h - side, by: side) {
                for x in stride(from: 0, through: w - side, by: side) {
                    for k in 0..<3 {
                        var sum = 0
                        for j in 0..<side { for i in 0..<side {
                            let p = ((y + j) * w + x + i) * 4 + k
                            sum += Int(mine[p]) - Int(theirs[p])
                        } }
                        worst = max(worst, abs(sum) / (side * side))
                    }
                }
            }
            return (below(0.5), below(0.9), worst)
        }
        func save(_ file: URL) throws {
            let w = texture.width, h = texture.height
            var bytes = try pixels()
            let c = CGContext(data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            let picture = NSBitmapImageRep(cgImage: try #require(c?.makeImage()))
            try #require(picture.representation(using: .png, properties: [:])).write(to: file)
        }
        func run(_ seconds: Double, step: Double = 0.2) throws {
            for _ in 0..<Int((seconds / step).rounded(.up)) {
                clock.now += step
                _ = try office.still(now: clock.now, wall: 1.7e12 + clock.now * 1000, dt: step, into: texture)
            }
        }
    }

    @Test(.enabled(if: haveGPU)) func theRoomFollowsTheTeam() throws {
        let s = try Studio()
        for (working, room) in [(6, "room-2-light"), (20, "room-6-light"), (5, "room-2-light"), (24, "room-7-light"), (0, "room-2-light"), (6, "room-2-light"), (30, "room-8-light")] {
            s.office.sessions(roster(working, idle: 3))
            try s.run(1)
            let r = s.office.currentReport()
            #expect(r.room == room, "\(working) working")
            #expect(r.people >= working)
        }
        s.office.layout(CGRect(x: 0, y: 0, width: 900, height: 600), scale: 2, background: CGColor(gray: 0.1, alpha: 1), dark: true)
        try s.run(0.4)
        #expect(s.office.currentReport().room == "room-8-dark")
        #expect(s.events.failure == nil)
    }

    @Test(.enabled(if: haveGPU)) func moreThanThirtyAtWorkIsTooMany() throws {
        let s = try Studio()
        s.office.sessions(roster(32))
        #expect(throws: OfficeAssetError.self) { try s.run(0.2) }
    }

    @Test(.enabled(if: haveGPU)) func everyoneCanBePointedAt() throws {
        let s = try Studio()
        s.office.sessions(roster(4, idle: 4))
        try s.run(3)
        let areas = s.office.hitAreas()
        #expect(Set(areas.map(\.key)) == Set((0..<8).map { "claude:\($0)" }))
        #expect(areas.count > 8)
        #expect(areas.allSatisfy { CGRect(x: -100, y: -100, width: 1100, height: 800).contains($0.rect) })
        s.office.sessions(roster(4))
        try s.run(60)
        #expect(Set(s.office.hitAreas().map(\.key)).count == 4)
        #expect(s.events.failure == nil)
    }

    /// Hidden for a while: only the last list counts afterwards, the time is
    /// not replayed, and the office's own rules hold again.
    @Test(.enabled(if: haveGPU)) func aPauseEndsWithTheNewestTeam() throws {
        let s = try Studio(), places = "JSON.stringify([...__sim.people.values()].map((p) => [p.key, p.x, p.y]))"
        s.office.sessions(roster(8, idle: 8))
        try s.run(40)
        let before = try s.office.ask(places)
        for team in [roster(20), roster(0), roster(5, idle: 6)] { s.office.sessions(team) }
        #expect(try s.office.ask(places) == before)
        s.clock.now += 3600
        _ = try s.office.still(now: s.clock.now, wall: 1.7e12 + s.clock.now * 1000, dt: 0, into: s.texture)
        #expect(try s.office.ask("[...__sim.people.values()].filter((p) => !p.leaving).map((p) => p.key).sort().join()") == (0..<11).map { "claude:\($0)" }.sorted().joined(separator: ","))
        // Those who stay seated did not jump; the rest set off from where they were.
        #expect(try s.office.ask("Math.max(...\(before).filter(([k]) => __sim.people.get(k)?.path.length).map(([k, x, y]) => Math.hypot(__sim.people.get(k).x - x, __sim.people.get(k).y - y)), 0)") == "0")
        try s.run(60)
        let broken = try s.office.ask("""
        (() => {
          const all = [...__sim.people.values()], bad = [];
          if (all.length !== 11) bad.push(`${all.length} people`);
          for (const [what, of] of [['desk', (p) => p.desk], ['place', (p) => p.poi]]) {
            const used = all.map(of).filter(Boolean);
            if (new Set(used).size !== used.length) bad.push(`two people at one ${what}`);
          }
          for (const p of all) {
            const works = Number(p.key.split(':')[1]) < 5;
            if (p.mode !== (works ? 'work' : 'wander')) bad.push(`${p.key} is ${p.mode}`);
            if (works && !p.desk) bad.push(`${p.key} works without a desk`);
            if (p.poi && p.poi.taken !== p.key) bad.push(`${p.key} sits in someone's place`);
          }
          for (const q of __sim.plan.pois) if (q.taken && !all.some((p) => p.poi === q)) bad.push(`${q.act} is kept for nobody`);
          for (const kind of ['pp', 'fb']) if (all.filter((p) => p.poi && p.poi.pair === kind).length % 2) bad.push(`one player at ${kind}`);
          return bad.join('; ');
        })()
        """)
        #expect(broken == "")
        #expect(s.events.failure == nil)
    }

    private struct Trace: Decodable {
        struct Area: Decodable {
            let key: String, rect: CGRect
            init(from d: any Decoder) throws {
                var c = try d.unkeyedContainer()
                key = try c.decode(String.self)
                let x0 = try c.decode(Double.self), x1 = try c.decode(Double.self), y0 = try c.decode(Double.self), y1 = try c.decode(Double.self)
                rect = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
            }
        }
        struct Someone: Decodable {}
        struct Frame: Decodable { let t: Double, off: Int, hit: [Area], people: [String: Someone] }
        let frames: [Frame]
    }

    /// Where everyone is on screen, against scripts/office-trace.cjs's
    /// recordings of the browser: OFFICE_TRACE=<recorded dir>:<another>…
    private static let traces = (ProcessInfo.processInfo.environment["OFFICE_TRACE"] ?? "").split(separator: ":").map { URL(fileURLWithPath: String($0)) }
    @Test(.enabled(if: haveGPU && !traces.isEmpty), arguments: traces) func everyoneIsWhereTheBrowserDrawsThem(dir: URL) throws {
        let trace = try JSONDecoder().decode(Trace.self, from: Data(contentsOf: dir.appendingPathComponent("office.json")))
        struct Meta: Decodable { let start: Double?, dark: Bool?, size: [Double]?, scale: Double?, pictures: [Double] }
        let meta = try JSONDecoder().decode(Meta.self, from: Data(contentsOf: dir.appendingPathComponent("meta.json")))
        let size = CGSize(width: meta.size?[0] ?? 900, height: meta.size?[1] ?? 560), scale = meta.scale ?? 1
        let s = try Studio(size: size, scale: scale)
        // The story counts from noon in Taipei unless told otherwise.
        if let t = meta.start { _ = try s.office.ask("globalThis.OFFICE_HOUR = 12 + (\(t) - Date.UTC(2026, 0, 5, 4)) / 3600e3; 1") }
        _ = try s.office.ask(String(contentsOf: officeAt.appendingPathComponent("scripts/office-scenario.js"), encoding: .utf8))
        _ = try s.office.ask("Math.random = OfficeScenario.random(OfficeScenario.SEED); 1")
        let start = Double(try s.office.ask("OfficeScenario.START"))!
        if meta.dark == true { s.office.layout(CGRect(origin: .zero, size: size), scale: scale, background: OfficeColor.css("#1e1e1c")!, dark: true) }
        func times(_ list: String) throws -> [Double] { try JSONDecoder().decode([Double].self, from: Data(s.office.ask("JSON.stringify(OfficeScenario.\(list).map((r) => r[0]))").utf8)) }
        let teams = try times("rosters"), mouse = try times("mouse")
        var next = 0, moved = 0, place = 0.0, width = 0.0, seen = 0
        for (n, f) in trace.frames.enumerated() {
            while next < teams.count, teams[next] <= f.t {
                s.office.sessions(try s.office.ask("JSON.stringify(OfficeScenario.rosters[\(next)][1].map((s) => ({ ...s, label: s.title, delegatingText: OfficeScenario.delegatingLabel(s) })))"))
                next += 1
            }
            while moved < mouse.count, mouse[moved] <= f.t {
                _ = try s.office.ask("Object.assign(__sim, OfficeScenario.mouse[\(moved)][1]); 1")
                moved += 1
            }
            let at = 1000 + (f.t * 1000).rounded() // and a hair, or 64600ms falls into the previous 200
            _ = try s.office.still(now: at / 1000 + 1e-7, wall: start + at, dt: n == 0 ? 0.25 : 0.1, into: s.texture)
            // OFFICE_PICTURES=<dir>: the same moments, to look at next to the browser's.
            if let out = ProcessInfo.processInfo.environment["OFFICE_PICTURES"], meta.pictures.contains(f.t) {
                let to = URL(fileURLWithPath: out).appendingPathComponent(dir.lastPathComponent)
                try FileManager.default.createDirectory(at: to, withIntermediateDirectories: true)
                try s.save(to.appendingPathComponent("office-\(Int(f.t))-room.png"))
            }
            let browser = dir.appendingPathComponent("office-\(Int(f.t))-room.png")
            if meta.pictures.contains(f.t) {
                let d = try s.difference(browser, block: size.width < 600 ? 4 : 1)
                #expect(d.half <= 3 && d.most <= 8 && d.worst <= 25, "\(dir.lastPathComponent) \(f.t) \(d)")
            }
            #expect(s.office.notShown().split(separator: " ").first.map(String.init) == (f.off > 0 ? "+\(f.off)" : nil), "\(f.t)")
            // Labels are redrawn every other step; in between they lag by one.
            guard n % 2 == 0 else { continue }
            // Bodies in the same order too: the last one under the cursor is meant.
            let bodies = s.office.hitAreas().prefix(f.people.count).map(\.key)
            try #require(bodies == f.hit.prefix(f.people.count).map(\.key), "\(f.t)")
            let mine = Dictionary(grouping: s.office.hitAreas(), by: \.key), theirs = Dictionary(grouping: f.hit, by: \.key)
            try #require(Set(mine.keys) == Set(theirs.keys), "\(f.t)")
            for (key, want) in theirs {
                let got = mine[key]!
                try #require(got.count == want.count, "\(f.t) \(key)")
                for (i, (a, b)) in zip(got, want).enumerated() {
                    let x = max(abs(a.rect.minX - b.rect.minX), abs(a.rect.maxX - b.rect.maxX)), y = max(abs(a.rect.minY - b.rect.minY), abs(a.rect.maxY - b.rect.maxY))
                    seen += 1
                    place = max(place, y, i == 0 ? x : 0)
                    width = max(width, x)
                }
            }
        }
        print("areas \(seen): within \(place), widths within \(width)")
        #expect(seen > 20_000)
        #expect(place < 0.1)
        // The recording is Chromium's, whose ⚙ is 7 wider than WebKit's and ours.
        #expect(width < 4)
    }

    @Test(.enabled(if: haveOffice)) func missingFilesAreReported() throws {
        let events = Events(), office = NativeOffice(assets: root.appendingPathComponent("nowhere"), office: officeAt) { events.add($0) }
        office.settle()
        #expect(events.failure?.contains("manifest") == true)
    }

    @Test func labelsRefuseWhatTheyCannotDraw() throws {
        let replay = LabelReplay(text: CanvasText()) { _ in nil }
        #expect(throws: Never.self) { try replay.picture([["save"], ["=", "fillStyle", "rgba(1,2,3,.5)"], ["beginPath"], ["arc", 0, 0, 5, 0, 6.3], ["fill"], ["fillText", "工作 👋", 0, 0], ["restore"]], scale: 2) }
        for bad: [Any] in [["clip"], ["=", "shadowBlur", 3], ["=", "fillStyle", "tomato"], ["drawImage", "/x.svg", 0, 0, 9, 9], ["arc", 0]] {
            #expect(throws: LabelReplay.Failure.self) { try replay.picture([bad], scale: 1) }
        }
    }

    @Test func zoomKeepsThePointUnderTheCursor() {
        var c = OfficeCamera(W: 16.6, D: 14.5, size: CGSize(width: 900, height: 600))
        c.orbit(dx: 40, dy: -30)
        let spot = SIMD3<Float>(4, 0, 9), before = c.project(spot, c.matrix.inverse)
        c.zoom(by: 1.7, at: CGPoint(x: CGFloat(before.x), y: CGFloat(before.y)))
        let after = c.project(spot, c.matrix.inverse)
        #expect(simd_distance(SIMD2(before.x, before.y), SIMD2(after.x, after.y)) < 0.1)
        c.zoom(by: 100, at: .zero)
        #expect(c.zoom == 4)
        c.orbit(dx: 0, dy: -10000)
        #expect(c.polar == 1.25)
    }
}
