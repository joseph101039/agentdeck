import Foundation
import simd

/// The browser office's view: Office3D.fitCamera3D's framing with
/// OrbitControls' limits.
struct OfficeCamera {
    private static let distance: Float = 40, startZoom: Float = 1.2
    static let polarRange: ClosedRange<Float> = 0.35...1.25, zoomRange: ClosedRange<Float> = 0.6...4
    private let W, D: Float
    private(set) var target: SIMD3<Float>, azimuth: Float = 0.143, polar: Float = 1.25
    private(set) var zoom: Float
    private var left: Float = -1, right: Float = 1, top: Float = 1, bottom: Float = -1
    private(set) var size = CGSize.zero

    init(W: Float, D: Float, size: CGSize) {
        self.W = W
        self.D = D
        target = [W / 2, 0.6, D / 2]
        zoom = size.height < 320 ? 1 : Self.startZoom
        fit(size)
    }

    /// Camera to world, looking down its -z.
    var matrix: float4x4 {
        let z = SIMD3<Float>(sin(polar) * sin(azimuth), cos(polar), sin(polar) * cos(azimuth))
        let x = simd_normalize(simd_cross([0, 1, 0], z)), y = simd_cross(z, x)
        return float4x4(SIMD4(x, 0), SIMD4(y, 0), SIMD4(z, 0), SIMD4(target + z * Self.distance, 1))
    }

    /// Fits the room's corners into the view, seen from the current angle.
    mutating func fit(_ new: CGSize) {
        let height = Float(max(120, new.height)), aspect = Float(max(160, new.width)) / height
        // Crossing the small-window threshold changes the default zoom too.
        if size.height > 0, (size.height < 320) != (new.height < 320) { zoom = new.height < 320 ? 1 : Self.startZoom }
        size = new
        let inv = matrix.inverse
        var lo = SIMD2<Float>(repeating: .infinity), hi = -lo
        for x in [0, W] {
            for y in [0, 2.4] as [Float] {
                for z in [0, D] {
                    let v = inv * SIMD4(x, y, z, 1)
                    lo = min(lo, SIMD2(v.x, v.y))
                    hi = max(hi, SIMD2(v.x, v.y))
                }
            }
        }
        var w = (hi.x - lo.x) * 1.06, h = (hi.y - lo.y) * 1.1
        // Leave room for screen-space badges and bubbles in a small window.
        if height < 320 { h *= height / max(80, height - 48) }
        // The closer start may cut off the sides, not heads or feet.
        else { h *= Self.startZoom }
        if w / h > aspect { h = w / aspect } else { w = h * aspect }
        let c = (lo + hi) / 2
        (left, right, top, bottom) = (c.x - w / 2, c.x + w / 2, c.y + h / 2, c.y - h / 2)
    }

    /// three.js scales the frustum by zoom around its own centre.
    var centre: SIMD2<Float> { [(left + right) / 2, (top + bottom) / 2] }
    var half: SIMD2<Float> { [(right - left) / 2 / zoom, (top - bottom) / 2 / zoom] }

    /// Points from the view's top left; z grows towards the viewer.
    func project(_ p: SIMD3<Float>, _ inverse: float4x4) -> SIMD3<Float> {
        let v = inverse * SIMD4(p, 1), n = (SIMD2(v.x, v.y) - centre) / half
        return [(n.x + 1) / 2 * Float(size.width), (1 - n.y) / 2 * Float(size.height), v.z]
    }

    mutating func orbit(dx: Float, dy: Float) {
        let k = 2 * Float.pi / Float(max(1, size.height))
        azimuth -= dx * k
        polar = min(Self.polarRange.upperBound, max(Self.polarRange.lowerBound, polar - dy * k))
    }

    mutating func pan(dx: Float, dy: Float) {
        let m = matrix, k = 2 * half.y / Float(max(1, size.height))
        target -= SIMD3(m.columns.0.x, m.columns.0.y, m.columns.0.z) * dx * k
        target += SIMD3(m.columns.1.x, m.columns.1.y, m.columns.1.z) * dy * k
    }

    /// Keeps whatever is under `point` where it is.
    mutating func zoom(by factor: Float, at point: CGPoint) {
        let was = zoom, n = SIMD2(Float(point.x / max(1, size.width)) * 2 - 1, 1 - Float(point.y / max(1, size.height)) * 2), before = half
        zoom = min(Self.zoomRange.upperBound, max(Self.zoomRange.lowerBound, zoom * factor))
        guard zoom != was else { return }
        let shift = n * (before - half), m = matrix
        target += SIMD3(m.columns.0.x, m.columns.0.y, m.columns.0.z) * shift.x + SIMD3(m.columns.1.x, m.columns.1.y, m.columns.1.z) * shift.y
    }
}
