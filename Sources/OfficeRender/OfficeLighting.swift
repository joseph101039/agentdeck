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

/// What three.js does to every pixel and SceneKit has no setting for, done in
/// the material so that no second pass is needed.
enum OfficeFinish {
    /// The fill light comes from the sky above and, weaker, from the ground.
    private static let hemisphere = """
    float3 up = (scn_frame.inverseViewTransform * float4(_surface.normal, 0.0)).xyz;
    _surface.ambientOcclusion = mix(0.21, 1.0, 0.5 * normalize(up).y + 0.5);
    """
    /// ACESFilmicToneMapping at the office's exposure of 1.15.
    /// The browser blends glass over finished sRGB values, not over light, so
    /// the picture is encoded here and drawn into a plain, not an sRGB, format.
    private static let film = """
    #pragma body
    float a = _output.color.a;
    float3 c = _output.color.rgb / max(a, 0.0001) * (1.15 / 0.6);
    c = float3x3(float3(0.59719, 0.07600, 0.02840), float3(0.35458, 0.90834, 0.13383), float3(0.04823, 0.01566, 0.83777)) * c;
    c = (c * (c + 0.0245786) - 0.000090537) / (c * (0.983729 * c + 0.4329510) + 0.238081);
    c = float3x3(float3(1.60475, -0.10208, -0.00327), float3(-0.53108, 1.10813, -0.07276), float3(-0.07367, -0.00605, 1.07602)) * c;
    c = saturate(c);
    c = select(1.055 * pow(c, float3(1.0 / 2.4)) - 0.055, c * 12.92, c <= 0.0031308);
    _output.color.rgb = c * a;
    """
    static func apply(_ node: SCNNode) {
        node.enumerateHierarchy { n, _ in
            for m in n.geometry?.materials ?? [] {
                m.shaderModifiers = m.lightingModel == .constant ? [.fragment: film] : [.surface: hemisphere, .fragment: film]
            }
        }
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
        sun.shadowColor = NSColor(white: 0, alpha: 1)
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
            lamps.append((light, CGFloat(l.intensity) * 0.991, l.name == "lamp"))
        }
        set(sun: 1.7, sky: 1.15, night: false)
    }

    /// The browser's own numbers for the time of day (NativeSim.fixtures).
    public func set(sun s: Float, sky a: Float, night: Bool) {
        // three.js spreads light over a half sphere: 1000 / pi.
        sun.intensity = CGFloat(s) * 318.3
        sky.intensity = CGFloat(a) * 318.3
        for l in lamps { l.light.intensity = l.nightOnly && !night ? 0 : l.full }
    }
}
