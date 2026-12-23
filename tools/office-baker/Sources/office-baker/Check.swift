import AppKit
import Metal
import OfficeRender
import SceneKit

/// Reads everything back with the app's own loader and holds it against the
/// export: numbers first, then a picture of each room next to the browser's.
func check(_ assetsAt: URL, against from: URL, pictures: URL) throws {
    let export = try decode(Export.self, from.appendingPathComponent("export.json")), assets = try OfficeAssets(folder: assetsAt)
    try FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
    var bad: [String] = []
    func expect(_ ok: Bool, _ what: @autoclosure () -> String) { if !ok { bad.append(what()) } }
    let m = assets.manifest
    expect(m.sources == export.sources, "sources differ from the export")
    expect(m.rooms.map(\.file) == export.rooms, "rooms differ from the export")
    expect(m.characters.map(\.file) == export.characters.map(\.file), "characters differ from the export")
    let stage = Stage()

    for info in m.rooms {
        let web = try decode(RoomExport.self, from.appendingPathComponent("\(info.file).json")), room = try assets.room(info.code)
        try checkRoom(room, web, expect)
        let lighting = OfficeLighting(room: info), scene = SCNScene()
        scene.rootNode.addChildNode(room.node)
        scene.rootNode.addChildNode(lighting.node)
        let mine = stage.picture(scene, camera: web.camera, clear: info.dark ? 0x1f1e1c : 0xffffff)
        guard let theirs = NSImage(contentsOf: from.appendingPathComponent("\(info.file).png")) else { throw Failure("no picture of \(info.file)") }
        try save(sideBySide([theirs, NSImage(cgImage: mine, size: stage.size)]), pictures.appendingPathComponent("\(info.file).png"))
    }
    print("rooms checked: \(m.rooms.count)")

    var worst: Float = 0, steps = 0
    for (look, web) in export.characters.enumerated() {
        for small in [false, true] {
            let body = try assets.body(look: look, small: small), k: Float = small ? 0.8 : 1
            expect(abs(body.node.simdScale.x - web.scale * k) < 1e-4, "\(web.file) scale \(body.node.simdScale.x)")
        }
        var images = 0
        try assets.body(look: look, small: false).node.enumerateHierarchy { n, _ in for k in n.geometry?.materials ?? [] where picture(k.diffuse.contents) != nil { images += 1 } }
        expect(images > 0, "\(web.file) has no texture")
        // Two people with the same look, one half the run ahead, through every
        // change from one clip to another.
        let one = try assets.body(look: look, small: false), two = try assets.body(look: look, small: false)
        func follow(_ b: OfficeBody, _ s: Export.Step, _ who: String) {
            b.play(s.clip)
            b.advance(s.dt)
            for (bone, at) in s.bones {
                guard let node = b.node.childNode(withName: bone, recursively: true) else { expect(false, "\(web.file) has no bone \(bone)"); continue }
                let w = node.convertPosition(SCNVector3(0.3, -0.4, 0.15), to: nil)
                let off = simd_length(SIMD3(Float(w.x), Float(w.y), Float(w.z)) - SIMD3(at[0], at[1], at[2]))
                worst = max(worst, off)
                expect(off < 0.001, "\(web.file) \(who) \(s.clip): \(bone) is \(off) off")
            }
        }
        let half = web.run.count / 2
        for s in web.run[..<half] { follow(one, s, "ahead") }
        for (a, b) in zip(web.run[half...], web.run[..<half]) { follow(one, a, "ahead"); follow(two, b, "behind") }
        steps += web.run.count
        expect(!web.run.isEmpty, "\(web.file) has no run")
        // Asleep: the clip's first frame, and still.
        two.hold("idle")
        let still = two.rightArm.simdWorldTransform
        two.advance(1)
        expect(two.rightArm.simdWorldTransform == still, "\(web.file) moves in its sleep")
    }
    print("characters checked: \(m.characters.count), \(steps) steps, worst bone \(worst)")
    let lineup = SCNScene(), clips = export.characters[0].clips.keys.sorted()
    for i in m.characters.indices {
        let b = try assets.body(look: i, small: false), clip = clips[i % clips.count]
        b.node.simdPosition = [Float(i) * 1.1, 0, 0]
        b.play(clip, fade: 0)
        b.advance(0.3)
        lineup.rootNode.addChildNode(b.node)
    }
    lineup.rootNode.addChildNode(OfficeLighting(room: m.rooms[0]).node)
    try save(NSImage(cgImage: stage.lineup(lineup, width: Float(m.characters.count) * 1.1), size: stage.size), pictures.appendingPathComponent("characters.png"))

    let size = try FileManager.default.contentsOfDirectory(at: assetsAt, includingPropertiesForKeys: [.fileSizeKey]).reduce(0) { try $0 + ($1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
    expect(size <= 15 << 20, "\(size / 1024) KB is over 15 MB")
    print("size \(size / 1024) KB")
    guard bad.isEmpty else { throw Failure("\(bad.count) problems:\n" + bad.prefix(30).joined(separator: "\n")) }
    print("all good")
}

/// SceneKit hands embedded textures back as the PNG they were stored as.
private func picture(_ c: Any?) -> NSImage? { c as? NSImage ?? (c as? Data).flatMap(NSImage.init(data:)) }

private func checkRoom(_ room: OfficeRoom, _ web: RoomExport, _ expect: (Bool, @autoclosure () -> String) -> Void) throws {
    let info = room.info
    expect(info.parts == web.manifest.parts, "\(info.file) parts differ")
    // Every mesh arrived, where it was and with its colours.
    var nodes: [SCNNode] = []
    room.node.enumerateHierarchy { n, _ in if n.geometry != nil { nodes.append(n) } }
    let order = web.meshes.filter { $0.group.isEmpty } + web.meshes.filter { !$0.group.isEmpty }
    let flat = nodes.filter { $0.parent === room.node } + nodes.filter { $0.parent !== room.node }
    guard flat.count == order.count else { expect(false, "\(info.file) has \(flat.count) meshes, not \(order.count)"); return }
    for (n, w) in zip(flat, order) {
        let g = n.geometry!, k = g.firstMaterial!, name = "\(info.file) \(w.name.isEmpty ? "mesh" : w.name)"
        expect(g.sources(for: .vertex).first?.data.count ?? 0 > 0 && g.elements.first?.primitiveCount == w.idx.count / 12, "\(name) lost triangles")
        expect(n.name == (w.name.isEmpty ? nil : w.name) && n.isHidden == w.hidden && n.castsShadow == w.cast && k.isDoubleSided == w.doubleSided, "\(name) flags differ")
        if w.map >= 0 {
            let mine = picture(k.diffuse.contents), theirs = NSImage(data: web.textures[w.map])
            expect(mine != nil && pixels(mine!) == pixels(theirs!), "\(name) texture differs")
        }
        let tint = w.map >= 0 ? k.multiply.contents : k.diffuse.contents
        expect(same(tint, w.color, alpha: w.map >= 0 ? 1 : w.opacity), "\(name) colour \(String(describing: tint)) is not \(w.color)")
        expect(same(k.emission.contents, w.emissive.map { $0 * w.glow }, alpha: 1), "\(name) glow differs")
        var lo = SIMD3<Float>(repeating: .infinity), hi = -lo
        w.pos.withUnsafeBytes { b in let f = b.bindMemory(to: Float.self); for i in stride(from: 0, to: f.count, by: 3) { let v = SIMD3(f[i], f[i + 1], f[i + 2]); lo = min(lo, v); hi = max(hi, v) } }
        let b = g.boundingBox
        expect(simd_length(SIMD3<Float>(b.min) - lo) < 1e-3 && simd_length(SIMD3<Float>(b.max) - hi) < 1e-3, "\(name) moved")
    }
    for (i, rod) in room.rods.enumerated() {
        let at = web.meshes.first { $0.group == "rod-\(i)" }!.origin
        expect(simd_length(rod.simdPosition - SIMD3(at[0], at[1], at[2])) < 1e-4 && !rod.childNodes.isEmpty, "\(info.file) rod \(i) moved")
    }
    // Moving parts are nodes of their own, not one shared by two names.
    let parts = room.screens + room.leds + room.windows + [room.arcade].compactMap { $0 }
    expect(Set(parts.map(ObjectIdentifier.init)).count == parts.count, "\(info.file) parts share a material")

    // Seats: measured on the baked room, the way the browser measures.
    func top(_ x: Float, _ y: Float) -> Float {
        var best: Float = 0
        for o in [SIMD2<Float>(0, 0), [0.09, 0], [-0.09, 0], [0, 0.09], [0, -0.09]] {
            for h in room.node.hitTestWithSegment(from: SCNVector3(x + o.x, 1.2, y + o.y), to: SCNVector3(x + o.x, 0, y + o.y), options: [SCNHitTestOption.searchMode.rawValue: SCNHitTestSearchMode.all.rawValue as NSNumber]) {
                let v = Float(h.worldCoordinates.y)
                if v < 0.75, v > best { best = v }
            }
        }
        return best
    }
    for (kind, spots, heights) in [("desk", web.seats.desks, info.desks), ("place", web.seats.pois, info.pois)] {
        expect(spots.count == heights.count, "\(info.file) \(kind) count")
        for (i, (s, h)) in zip(spots, heights).enumerated() where h > 0 {
            let t = top(s[0], s[1])
            expect(abs(t - h) < 0.01, "\(info.file) \(kind) \(i): seat \(h), measured \(t)")
        }
    }
    expect(info.desks.allSatisfy { $0 > 0.05 } && info.desks.count == info.pods * 4, "\(info.file) desk seats")
}

private func same(_ contents: Any?, _ want: [Float], alpha: Float) -> Bool {
    guard let contents else { return false }
    let c: CGColor
    if let n = contents as? NSColor { c = n.cgColor } else if CFGetTypeID(contents as CFTypeRef) == CGColor.typeID { c = contents as! CGColor } else { return false }
    guard let l = c.converted(to: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!, intent: .defaultIntent, options: nil)?.components else { return false }
    return zip(l, want + [alpha]).allSatisfy { abs(Float($0) - $1) < 0.004 }
}

private func pixels(_ image: NSImage) -> Data {
    guard let c = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return Data() }
    var out = Data(count: c.width * c.height * 4)
    out.withUnsafeMutableBytes { b in
        let g = CGContext(data: b.baseAddress, width: c.width, height: c.height, bitsPerComponent: 8, bytesPerRow: c.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        g.draw(c, in: CGRect(x: 0, y: 0, width: c.width, height: c.height))
    }
    return out
}

private func sideBySide(_ images: [NSImage]) -> NSImage {
    let w = images.map(\.size.width).reduce(0, +), h = images.map(\.size.height).max()!
    return NSImage(size: NSSize(width: w, height: h), flipped: false) { _ in
        var x: CGFloat = 0
        for i in images { i.draw(in: NSRect(x: x, y: 0, width: i.size.width, height: i.size.height)); x += i.size.width }
        return true
    }
}

private func save(_ image: NSImage, _ url: URL) throws {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(image.size.width), pixelsHigh: Int(image.size.height), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    image.draw(in: NSRect(origin: .zero, size: image.size))
    NSGraphicsContext.restoreGraphicsState()
    try rep.representation(using: .png, properties: [:])!.write(to: url)
}

/// Draws a scene without a window.
private final class Stage {
    let size = CGSize(width: 1100, height: 700)
    private let renderer = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)

    func picture(_ scene: SCNScene, camera: RoomExport.Camera, clear: Int) -> CGImage {
        let c = SCNCamera(), n = SCNNode(), v = camera.m
        c.usesOrthographicProjection = true
        c.zNear = 0.1
        c.zFar = 200
        c.orthographicScale = Double((camera.top - camera.bottom) / 2 / camera.zoom)
        var t = float4x4(SIMD4(v[0], v[1], v[2], v[3]), SIMD4(v[4], v[5], v[6], v[7]), SIMD4(v[8], v[9], v[10], v[11]), SIMD4(v[12], v[13], v[14], v[15]))
        // three.js keeps the frustum off centre; SceneKit's is centred.
        t.columns.3 += t.columns.0 * ((camera.left + camera.right) / 2) + t.columns.1 * ((camera.top + camera.bottom) / 2)
        n.camera = c
        n.simdTransform = t
        scene.rootNode.addChildNode(n)
        scene.background.contents = OfficeColor.hex(clear)
        renderer.scene = scene
        renderer.pointOfView = n
        return shot()
    }

    func lineup(_ scene: SCNScene, width: Float) -> CGImage {
        let c = SCNCamera(), n = SCNNode()
        c.usesOrthographicProjection = true
        c.orthographicScale = Double(width / 2 * 0.65)
        n.camera = c
        n.simdPosition = [width / 2 - 0.5, 1.4, 6]
        n.simdEulerAngles.x = -0.15
        scene.rootNode.addChildNode(n)
        scene.background.contents = NSColor.lightGray
        renderer.scene = scene
        renderer.pointOfView = n
        return shot()
    }

    private func shot() -> CGImage {
        renderer.snapshot(atTime: 0, with: size, antialiasingMode: .multisampling4X).cgImage(forProposedRect: nil, context: nil, hints: nil)!
    }
}
