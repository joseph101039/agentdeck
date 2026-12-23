import Foundation
import JavaScriptCore

/// The browser office's own rules (office.js, unmodified) running in
/// JavaScriptCore, without a page. Use it from one queue only.
final class OfficeSim {
    struct Failure: Error, CustomStringConvertible { let description: String }
    enum Pose: Int { case stand, sit, lie }
    enum Held: Int { case nothing, cup, water, book }
    struct Person {
        var id = 0, look = 0, small = false
        var x: Float = 0, y: Float = 0
        /// nil: no opinion, face the way they move.
        var face: Float?
        var clip = "", pose = Pose.stand
        /// Seat height by the floor plan, for a place without a measured one.
        var seat: Float = 0, head: Float = 0
        var desk = -1, place = -1
        var held = Held.nothing
    }
    struct State { var room = "", hot = false, offDuty = "", people: [Person] = [] }
    struct Fixtures: Decodable {
        struct Sky: Decodable { let sky: Int; let sun, amb: Float; let night: Bool }
        let screens: [[Double]]
        let leds: [Double]
        let arcadeHue: Double
        let sky: Sky
    }
    struct Games: Decodable { let ball: [Float]?; let rods: [[Float]]? }
    struct Label: Decodable {
        struct Box: Decodable { let x0, x1, y0, y1: Double }
        let key: String
        let boxes: [Box]
        let y0: Double
    }

    private let js = JSContext()!
    private var trouble: String?
    private let step, labelsCall, fixturesCall, gamesCall: JSValue
    private let rows: UnsafeMutablePointer<Double>
    private static let row = 14, most = 256
    private var clips: [String] = []
    private var keys: [Int: String] = [:], ids: [String: Int] = [:]
    private var room = "", offDuty = ""

    /// `office` is the folder that holds public/office.js.
    init(office: URL, width: @escaping (String, String) -> Double, hasImage: @escaping (String) -> Bool) throws {
        let measure: @convention(block) (String, String) -> Double = { width($1, $0) }
        let image: @convention(block) (String) -> Bool = { hasImage($0) }
        js.setObject(measure, forKeyedSubscript: "__measure" as NSString)
        js.setObject(image, forKeyedSubscript: "__image" as NSString)
        var first: String?
        js.exceptionHandler = { _, e in if first == nil { first = "\(e?.toString() ?? "?") \(e?.objectForKeyedSubscript("stack")?.toString() ?? "")" } }
        // Our memory, lent to JavaScript: a pointer into an array of its own
        // is only good until the next call.
        let size = Self.row * (Self.most + 1)
        let rows = UnsafeMutablePointer<Double>.allocate(capacity: size)
        rows.initialize(repeating: 0, count: size)
        self.rows = rows
        let lent = JSObjectMakeTypedArrayWithBytesNoCopy(js.jsGlobalContextRef, kJSTypedArrayTypeFloat64Array, rows, size * MemoryLayout<Double>.stride, { bytes, _ in bytes?.deallocate() }, nil, nil)
        js.setObject(lent.flatMap { [js] in JSValue(jsValueRef: $0, in: js) }, forKeyedSubscript: "__rows" as NSString)
        js.evaluateScript(Self.shim)
        for name in ["office.js", "office-native-sim.js"] {
            let file = office.appendingPathComponent("public/\(name)")
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { throw Failure(description: "no \(name)") }
            js.evaluateScript(text, withSourceURL: file)
        }
        js.evaluateScript(Self.host)
        guard first == nil, let s = js.objectForKeyedSubscript("__step"),
              let l = js.objectForKeyedSubscript("__labels"), let f = js.objectForKeyedSubscript("__fixtures"), let g = js.objectForKeyedSubscript("__games")
        else { throw Failure(description: first ?? "office.js did not start") }
        (step, labelsCall, fixturesCall, gamesCall) = (s, l, f, g)
        js.exceptionHandler = { [weak self] _, e in
            if self?.trouble == nil { self?.trouble = "\(e?.toString() ?? "?") \(e?.objectForKeyedSubscript("stack")?.toString() ?? "")" }
        }
    }

    private func check() throws { if let trouble { throw Failure(description: trouble) } }

    private func call(_ name: String, _ args: [Any]) throws {
        js.objectForKeyedSubscript(name)?.call(withArguments: args)
        try check()
    }

    func resize(_ size: CGSize) throws { try call("__resize", [size.width, size.height]) }
    func setDark(_ dark: Bool) throws { try call("__setDark", [dark]) }
    func setSessions(_ json: String, wall: Double) throws { try call("__sessions", [json, wall]) }
    func setOptions(showAgent: Bool, offDuty: String) throws { try call("__options", [showAgent, offDuty]) }
    func setHover(_ key: String?) throws { try call("__set", ["hoverKey", key ?? NSNull()]) }
    func setHold(_ key: String?) throws { try call("__set", ["holdKey", key ?? NSNull()]) }

    /// `now` and `wall` in milliseconds, `dt` in seconds.
    func advance(now: Double, wall: Double, dt: Double) throws -> State {
        let count = step.call(withArguments: [now, wall, dt])?.toInt32() ?? -1
        try check()
        guard count >= 0, count <= Self.most else { throw Failure(description: "\(count) people") }
        if rows[0] != 0, let news = js.objectForKeyedSubscript("__news")?.toDictionary() {
            room = news["room"] as? String ?? room
            offDuty = news["offDuty"] as? String ?? offDuty
            clips = news["clips"] as? [String] ?? clips
            keys = [:]
            ids = [:]
            for (id, key) in news["keys"] as? [String: String] ?? [:] { if let n = Int(id) { keys[n] = key; ids[key] = n } }
        }
        var s = State(room: room, hot: rows[1] != 0, offDuty: offDuty)
        s.people.reserveCapacity(Int(count))
        for i in 0..<Int(count) {
            let r = rows + (i + 1) * Self.row
            guard let clip = clips.indices.contains(Int(r[6])) ? clips[Int(r[6])] : nil, let pose = Pose(rawValue: Int(r[7])), let held = Held(rawValue: Int(r[12])) else { throw Failure(description: "bad row") }
            s.people.append(Person(id: Int(r[0]), look: Int(r[1]), small: r[2] != 0, x: Float(r[3]), y: Float(r[4]), face: r[5].isNaN ? nil : Float(r[5]), clip: clip, pose: pose,
                                   seat: Float(r[8]), head: Float(r[9]), desk: Int(r[10]), place: Int(r[11]), held: held))
        }
        return s
    }

    func key(_ id: Int) -> String? { keys[id] }
    func id(_ key: String) -> Int? { ids[key] }

    /// Labels that changed, with their drawing calls (see LabelReplay).
    func labels(all: Bool = false) throws -> [(label: Label, ops: [[Any]])] {
        let text = labelsCall.call(withArguments: [all])?.toString() ?? ""
        try check()
        guard !text.isEmpty, let list = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]] else { return [] }
        return try list.map { m in
            guard let key = m["key"] as? String, let ops = m["ops"] as? [[Any]], let y0 = m["y0"] as? Double, let boxes = m["boxes"] as? [[String: Any]] else { throw Failure(description: "bad label") }
            return (Label(key: key, boxes: try boxes.map { b in
                guard let x0 = b["x0"] as? Double, let x1 = b["x1"] as? Double, let t = b["y0"] as? Double, let e = b["y1"] as? Double else { throw Failure(description: "bad label box") }
                return Label.Box(x0: x0, x1: x1, y0: t, y1: e)
            }, y0: y0), ops)
        }
    }

    func fixtures(wall: Double) throws -> Fixtures { try decode(fixturesCall, [wall]) }
    func games() throws -> Games { try decode(gamesCall, []) }

    private func decode<T: Decodable>(_ f: JSValue, _ args: [Any]) throws -> T {
        let text = f.call(withArguments: args)?.toString() ?? ""
        try check()
        return try JSONDecoder().decode(T.self, from: Data(text.utf8))
    }

    /// Runs a test script in the same world.
    func evaluate(_ script: String) throws -> String {
        let v = js.evaluateScript(script)
        try check()
        return v?.toString() ?? ""
    }

    // MARK: - The browser around office.js

    /// Just enough browser. The app owns the clock, so the office's own loop
    /// never starts. Node runs this same text in the tests.
    static let shim = #"""
    var window = globalThis;
    var __now = 0, __wall = 0, __dark = false, __size = { width: 800, height: 500 };
    var performance = { now: () => __now };
    Date.now = () => __wall;
    var console = { log() {}, warn() {}, error() {} };
    var requestAnimationFrame = () => 0, cancelAnimationFrame = () => {}, setTimeout = () => 0, clearTimeout = () => {};
    var devicePixelRatio = 1;
    var __target = () => {
      const on = {};
      return {
        addEventListener(t, f) { (on[t] = on[t] || new Set()).add(f); },
        removeEventListener(t, f) { if (on[t]) on[t].delete(f); },
        fire(t, e) { for (const f of on[t] || []) f(e); },
      };
    };
    var __theme = __target();
    Object.defineProperty(__theme, 'matches', { get: () => __dark });
    var matchMedia = () => __theme;
    var __setDark = (d) => { if (d !== __dark) { __dark = d; __theme.fire('change', {}); } };
    var ResizeObserver = function () { this.observe = this.disconnect = () => {}; };
    class Image {
      constructor() { this.complete = false; this.naturalWidth = 0; }
      set src(v) { this._src = v; if (__image(v)) { this.complete = true; this.naturalWidth = 24; } }
      get src() { return this._src; }
    }
    // A canvas context that writes down what it is told. begin() puts it back
    // in a canvas's initial state, so every recording can be drawn alone. A
    // feature the app cannot draw is an error, and the page goes back to WebGL.
    var __widths = new Map();
    function __recorder() {
      const INITIAL = {
        globalAlpha: 1, fillStyle: '#000000', strokeStyle: '#000000', lineWidth: 1, font: '10px sans-serif',
        textAlign: 'start', textBaseline: 'alphabetic', imageSmoothingEnabled: true, imageSmoothingQuality: 'low',
      };
      let state = { ...INITIAL }, stack = [], ops = [];
      const c = {
        begin() { state = { ...INITIAL }; stack = []; ops = []; },
        end() { if (stack.length) throw new Error('canvas: save without restore'); return ops; },
        save() { stack.push({ ...state }); ops.push(['save']); },
        restore() { if (stack.length) state = stack.pop(); ops.push(['restore']); },
        measureText(t) {
          const k = state.font + '|' + t;
          let w = __widths.get(k);
          if (w === undefined) { w = __measure(state.font, t); if (__widths.size > 4000) __widths.clear(); __widths.set(k, w); }
          return { width: w };
        },
      };
      for (const k of ['arc', 'arcTo', 'beginPath', 'closePath', 'moveTo', 'lineTo', 'fill', 'stroke', 'fillText', 'drawImage']) c[k] = (...a) => { ops.push([k, ...a.map((x) => (x instanceof Image ? x.src : x))]); };
      return new Proxy(c, {
        get(o, k) { if (k in o) return o[k]; if (k in state) return state[k]; throw new Error('canvas: ' + String(k)); },
        set(o, k, v) {
          if (!(k in state)) throw new Error('canvas: ' + String(k));
          if (state[k] !== v) { state[k] = v; ops.push(['=', k, v]); }
          return true;
        },
      });
    }
    var __element = () => Object.assign(__target(), {
      style: {}, classList: { add() {}, remove() {}, toggle() {} }, appendChild() {}, remove() {},
      getBoundingClientRect: () => ({ left: 0, top: 0, ...__size }), getContext: __recorder,
    });
    var document = Object.assign(__target(), { createElement: __element, hidden: false });
    """#

    private static let host = #"""
    var __sim = new NativeSim(__element(), { label: (s) => s.label });
    __sim.delegatingLabel = (s) => s.delegatingText;
    var __ROW = 14, __ids = new Map(), __next = 1, __news = null, __told = '';
    var __clips = [], __POSE = { sit: 1, lie: 2 }, __HOLD = { cup: 1, water: 2, book: 3 };
    var __resize = (width, height) => { __size = { width, height }; __sim.resize(); };
    var __sessions = (json, wall) => { __wall = wall; __sim.update(JSON.parse(json)); };
    var __options = (showAgent, offDuty) => { __sim.showAgent = showAgent; __sim.offDutyLabel = offDuty; };
    var __set = (name, v) => { __sim[name] = v; };
    var __step = (now, wall, dt) => {
      __now = now; __wall = wall;
      const s = __sim.advance(now, dt), here = new Set();
      let o = __ROW, fresh = false;
      for (const p of s.people) {
        here.add(p.key);
        if (!__ids.has(p.key)) { __ids.set(p.key, __next++); fresh = true; }
        let clip = __clips.indexOf(p.clip);
        if (clip < 0) { clip = __clips.push(p.clip) - 1; fresh = true; }
        if (o < __rows.length) {
          const row = [__ids.get(p.key), p.look, p.small ? 1 : 0, p.x, p.y, p.face == null ? NaN : p.face, clip, __POSE[p.pose] || 0, p.sitZ || 0, p.head, p.desk, p.poi, __HOLD[p.hold] || 0, 0];
          __rows.set(row, o);
        }
        o += __ROW;
      }
      for (const k of __ids.keys()) if (!here.has(k)) { __ids.delete(k); fresh = true; }
      const told = s.room + '|' + s.offDuty;
      if (told !== __told) { __told = told; fresh = true; }
      if (fresh) __news = { room: s.room, offDuty: s.offDuty, clips: __clips, keys: Object.fromEntries([...__ids].map(([k, i]) => [i, k])) };
      __rows[0] = fresh ? 1 : 0;
      __rows[1] = s.hot ? 1 : 0;
      return s.people.length;
    };
    var __labels = (all) => { const l = __sim.labels(all); return l.length ? JSON.stringify(l) : ''; };
    var __fixtures = (wall) => JSON.stringify(__sim.fixtures(wall));
    var __games = () => JSON.stringify(__sim.games());
    """#
}
