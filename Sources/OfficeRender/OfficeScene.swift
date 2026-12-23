import AppKit
import Metal
import SceneKit

/// The room and the people in it, drawn with SceneKit. Use from one queue.
final class OfficeScene {
    static let height: Float = 0.92
    /// The sit pose's torso leans back past its origin; sliding the body
    /// forward rests the back against the backrest instead of in it.
    private static let sitForward: Float = 0.16

    private let assets: OfficeAssets, scene = SCNScene(), renderer: SCNRenderer, commands: MTLCommandQueue, eye = SCNNode()
    private(set) var room: OfficeRoom?
    private var lighting: OfficeLighting?
    private var actors: [Int: Actor] = [:]
    /// Bodies whose person left, by look, and every room seen so far. SceneKit's
    /// renderer never lets go of what it has drawn, so it is used again.
    private var spare: [Int: [Actor]] = [:]
    private var known: [String: (room: OfficeRoom, lighting: OfficeLighting)] = [:]
    private var colour: MTLTexture?, depth: MTLTexture?
    private var clear = MTLClearColor(red: 1, green: 1, blue: 1, alpha: 1)

    private final class Actor {
        let body: OfficeBody, props = SCNNode(), cup: SCNNode, book: SCNNode
        let look: Int
        var yaw: Float = 0, at = SIMD2<Float>.zero
        init(body: OfficeBody, look: Int) {
            self.body = body
            self.look = look
            cup = SCNNode(geometry: SCNCone(topRadius: 0.05, bottomRadius: 0.04, height: 0.1))
            book = SCNNode(geometry: SCNBox(width: 0.22, height: 0.28, length: 0.04, chamferRadius: 0))
            for (n, c) in [(cup, 0xffffff), (book, 0xc96442)] {
                let m = SCNMaterial()
                m.lightingModel = .physicallyBased
                m.roughness.contents = 1.0
                m.diffuse.contents = OfficeColor.hex(c)
                n.geometry?.materials = [m]
                n.isHidden = true
                props.addChildNode(n)
            }
            OfficeFinish.apply(props)
        }
    }

    init(assets: OfficeAssets, device: MTLDevice) throws {
        guard let q = device.makeCommandQueue() else { throw OfficeAssetError.missing("Metal queue") }
        self.assets = assets
        commands = q
        renderer = SCNRenderer(device: device)
        renderer.scene = scene
        let c = SCNCamera()
        c.usesOrthographicProjection = true
        c.zNear = 0.1
        c.zFar = 200
        eye.camera = c
        scene.rootNode.addChildNode(eye)
        renderer.pointOfView = eye
    }

    /// Swaps the room; people keep their places and headings.
    func enter(_ code: String) throws {
        guard room?.info.code != code else { return }
        let (new, light) = try known[code] ?? {
            let new = try assets.room(code)
            return (new, OfficeLighting(room: new.info))
        }()
        known[code] = (new, light)
        room?.node.removeFromParentNode()
        lighting?.node.removeFromParentNode()
        scene.rootNode.addChildNode(new.node)
        scene.rootNode.addChildNode(light.node)
        room = new
        lighting = light
    }

    var things: Int { scene.rootNode.childNodes.count }

    /// With our own render pass SceneKit leaves `scene.background` out.
    func setBackground(_ c: CGColor) {
        guard let k = c.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil)?.components, k.count >= 3 else { return }
        clear = MTLClearColor(red: k[0], green: k[1], blue: k[2], alpha: 1)
    }

    /// The point above each head, where the labels go. Same order as given.
    func place(_ people: [OfficeSim.Person], dt: Double) throws -> [SIMD3<Float>] {
        guard let room else { throw OfficeAssetError.missing("room") }
        let here = Set(people.map(\.id))
        for (id, a) in actors where !here.contains(id) {
            a.body.node.removeFromParentNode()
            a.props.removeFromParentNode()
            actors[id] = nil
            spare[a.look, default: []].append(a)
        }
        var heads: [SIMD3<Float>] = [], sleeping = false
        for p in people {
            let at = SIMD2(p.x, p.y), size: Float = p.small ? 0.8 : 1
            let a = try actors[p.id] ?? {
                let a = try spare[p.look]?.popLast() ?? Actor(body: assets.body(look: p.look), look: p.look)
                a.body.start(small: p.small)
                a.yaw = 0
                a.at = at
                scene.rootNode.addChildNode(a.body.node)
                scene.rootNode.addChildNode(a.props)
                actors[p.id] = a
                return a
            }()
            a.body.small = p.small
            let moved = at - a.at
            a.at = at
            var want = p.face
            if want == nil, simd_length(moved) > 0.001 { want = atan2(moved.x, moved.y) }
            let seat = p.pose == .sit ? self.seat(p, room.info) : 0
            if p.pose == .lie {
                // Asleep: on the back, head on the pillow, and still. No
                // easing into bed: a half-turned body would lie across it.
                a.yaw = want ?? a.yaw
                a.body.hold("idle")
                set(a.body.node, [p.head - 0.2 + Self.height * size, p.seat + 0.12, p.y], simd_quatf(angle: a.yaw, axis: [0, 1, 0]) * simd_quatf(angle: -.pi / 2, axis: [1, 0, 0]))
                heads.append([p.head, p.seat + 0.45 + 0.05, p.y])
                sleeping = true
            } else {
                if let want {
                    let d = want - a.yaw
                    a.yaw += atan2(sin(d), cos(d)) * (1 - exp(-Float(dt) * 10))
                }
                a.body.play(p.clip)
                a.body.advance(dt)
                let forward = p.pose == .sit ? Self.sitForward : 0
                set(a.body.node, [p.x + sin(a.yaw) * forward, seat, p.y + cos(a.yaw) * forward], simd_quatf(angle: a.yaw, axis: [0, 1, 0]))
                heads.append([p.x, (p.pose == .sit ? seat + Self.height * 0.8 * size : Self.height * size) + 0.05, p.y])
            }
            let held = p.pose == .lie ? .nothing : p.held
            show(a.cup, held == .cup || held == .water)
            show(a.book, held == .book)
            if held != .nothing {
                let hand = a.body.rightArm.simdConvertPosition(SIMD3<Float>(OfficeBody.hand), to: nil)
                set(a.props, hand, simd_quatf(angle: a.yaw, axis: [0, 1, 0]))
                a.cup.geometry?.firstMaterial?.diffuse.contents = OfficeColor.hex(held == .water ? 0x9fd3ff : 0xffffff)
            }
        }
        if let cover = room.cover { show(cover, sleeping) }
        return heads
    }

    private func seat(_ p: OfficeSim.Person, _ info: OfficeManifest.Room) -> Float {
        let measured = info.desks.indices.contains(p.desk) ? info.desks[p.desk] : info.pois.indices.contains(p.place) ? info.pois[p.place] : 0
        return measured > 0 ? measured : p.seat
    }

    private func set(_ n: SCNNode, _ at: SIMD3<Float>, _ turn: simd_quatf) {
        if n.simdPosition != at { n.simdPosition = at }
        if n.simdOrientation != turn { n.simdOrientation = turn }
    }

    private func show(_ n: SCNNode, _ on: Bool) { if n.isHidden == on { n.isHidden = !on } }

    func set(_ f: OfficeSim.Fixtures) {
        guard let room else { return }
        lighting?.set(sun: f.sky.sun, sky: f.sky.amb, night: f.sky.night)
        let sky = OfficeColor.hex(f.sky.sky)
        for w in room.windows {
            w.diffuse.contents = sky
            w.emission.contents = sky
            w.emission.intensity = 0.6
        }
        for (m, s) in zip(room.screens, f.screens) where s.count == 2 {
            m.emission.contents = OfficeColor.hex(Int(s[0]))
            m.emission.intensity = CGFloat(s[1])
        }
        for (m, v) in zip(room.leds, f.leds) { m.emission.intensity = CGFloat(v) }
        // three.js mixes HSL in linear light: saturation 0.7, lightness 0.5.
        room.arcade?.emission.contents = OfficeColor.linear([0, 4, 2].map { (n: Float) in
            let k = (n + Float(f.arcadeHue) * 6).truncatingRemainder(dividingBy: 6)
            return 0.15 + 0.7 * min(1, max(0, abs(k - 3) - 1))
        })
    }

    func set(_ g: OfficeSim.Games) {
        guard let room else { return }
        if let ball = room.ball {
            show(ball, g.ball != nil)
            if let at = g.ball, at.count == 3 { ball.simdPosition = SIMD3(at[0], at[1], at[2]) }
        }
        for (i, rod) in room.rods.enumerated() {
            let v = g.rods.flatMap { $0.indices.contains(i) && $0[i].count == 2 ? $0[i] : nil } ?? [0, 0]
            rod.simdPosition = room.rodHomes[i] + [0, 0, v[0]]
            rod.simdEulerAngles.z = v[1]
        }
    }

    func look(_ c: OfficeCamera) {
        var m = c.matrix
        // SceneKit's frustum is centred, three.js's is not.
        m.columns.3 += m.columns.0 * c.centre.x + m.columns.1 * c.centre.y
        if eye.simdTransform != m { eye.simdTransform = m }
        if eye.camera?.orthographicScale != Double(c.half.y) { eye.camera?.orthographicScale = Double(c.half.y) }
    }

    /// With a drawable the picture appears together with the layer changes of
    /// the current CATransaction. `done` hears whether the GPU managed.
    func draw(into t: MTLTexture, at time: Double, present: CAMetalDrawable?, done: @escaping @Sendable ((any Error)?) -> Void) throws {
        if colour?.width != t.width || colour?.height != t.height || colour?.pixelFormat != t.pixelFormat {
            func make(_ f: MTLPixelFormat) -> MTLTexture? {
                let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: f, width: t.width, height: t.height, mipmapped: false)
                d.textureType = .type2DMultisample
                d.sampleCount = 4
                d.usage = .renderTarget
                d.storageMode = .memoryless
                return t.device.makeTexture(descriptor: d)
            }
            colour = make(t.pixelFormat)
            depth = make(.depth32Float)
        }
        let pass = MTLRenderPassDescriptor()
        guard let colour, let depth, let buffer = commands.makeCommandBuffer(), let a = pass.colorAttachments[0] else { throw OfficeAssetError.missing("render target") }
        a.texture = colour
        a.resolveTexture = t
        a.loadAction = .clear
        a.clearColor = clear
        a.storeAction = .multisampleResolve
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.clearDepth = 1
        renderer.render(atTime: time, viewport: CGRect(x: 0, y: 0, width: t.width, height: t.height), commandBuffer: buffer, passDescriptor: pass)
        buffer.addCompletedHandler { b in done(b.status == .completed ? nil : b.error ?? OfficeAssetError.missing("GPU answer")) }
        buffer.commit()
        if let present {
            buffer.waitUntilScheduled()
            present.present()
        }
    }
}
