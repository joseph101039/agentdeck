import AppKit
import SceneKit

/// Linear colours, as three.js keeps them.
public enum OfficeColor {
    static let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    public static func linear(_ c: [Float], alpha: Float = 1) -> CGColor {
        CGColor(colorSpace: space, components: [CGFloat(c[0]), CGFloat(c[1]), CGFloat(c[2]), CGFloat(alpha)])!
    }
    public static func hex(_ v: Int) -> CGColor {
        func part(_ shift: Int) -> Float {
            let s = Float((v >> shift) & 255) / 255
            return s <= 0.04045 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
        }
        return linear([part(16), part(8), part(0)])
    }
}

/// The sun, the sky's fill light and the room's own lamps. three.js and
/// SceneKit measure light differently; the factors here translate.
public final class OfficeLighting {
    public let node = SCNNode()
    private let sun = SCNLight(), sky = SCNLight()
    private var lamps: [(light: SCNLight, full: CGFloat, nightOnly: Bool)] = []

    public init(room: OfficeManifest.Room) {
        let centre = SIMD3<Float>(room.W / 2, 0.6, room.D / 2)
        sun.type = .directional
        sun.color = OfficeColor.hex(0xfff1dc)
        sun.castsShadow = true
        sun.shadowMapSize = CGSize(width: 2048, height: 2048)
        sun.orthographicScale = CGFloat(max(room.W, room.D) * 0.75)
        sun.zNear = 1
        sun.zFar = 50
        sun.automaticallyAdjustsShadowProjection = false
        sun.shadowMode = .forward
        sun.shadowSampleCount = 8
        sun.shadowRadius = 2
        sun.shadowColor = NSColor(white: 0, alpha: 0.55)
        let s = SCNNode()
        s.light = sun
        s.simdPosition = [centre.x - 6, 14, centre.z - 3]
        s.simdLook(at: centre)
        node.addChildNode(s)

        sky.type = .ambient
        sky.color = OfficeColor.hex(0xfff8ee)
        let a = SCNNode()
        a.light = sky
        node.addChildNode(a)

        for l in room.lights ?? [] {
            let light = SCNLight(), n = SCNNode()
            light.type = .omni
            light.color = OfficeColor.linear(l.color)
            light.attenuationStartDistance = 0
            light.attenuationEndDistance = CGFloat(l.distance)
            n.light = light
            n.simdPosition = SIMD3(l.at[0], l.at[1], l.at[2])
            node.addChildNode(n)
            lamps.append((light, CGFloat(l.intensity) * 30, l.name == "lamp"))
        }
        set(sun: 1.7, sky: 1.15, night: false)
    }

    /// The browser's own numbers for the time of day (NativeSim.fixtures).
    public func set(sun s: Float, sky a: Float, night: Bool) {
        sun.intensity = CGFloat(s) * 470
        sky.intensity = CGFloat(a) * 365
        for l in lamps { l.light.intensity = l.nightOnly && !night ? 0 : l.full }
    }
}
