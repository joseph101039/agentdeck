import SceneKit
import simd

/// One movement of a character, as three.js loaded it.
public struct OfficeClip: Codable, Sendable {
    public struct Track: Codable, Sendable {
        public var bone: String
        /// Quaternions when true, positions otherwise.
        public var turns: Bool
        public var times, values: [Float]
    }
    public var duration: Double
    public var tracks: [Track]
}

/// One person's body, with bones of their own.
///
/// The bones are posed here rather than by SceneKit's animation system,
/// which cannot cross-fade these clips: a fade longer than the clip never
/// completes, and a bone only the old clip moved stays where it was left.
/// The mixing follows three.js, so both offices show the same poses.
public final class OfficeBody {
    public let node: SCNNode
    public let rightArm: SCNNode
    /// Where a cup or book is held, in the right arm's space.
    public static let hand = SCNVector3(0, -0.4, 0.15)

    private struct Bone { let node: SCNNode; let turn: simd_quatf; let place: SIMD3<Float> }
    private struct Track { let bone: Int; let turns: Bool; let times, values: [Float] }
    private struct Playing { let clip: String; var time = 0.0, weight: Float = 1, fade: Float = 0 }
    private let bones: [Bone]
    private let clips: [String: (duration: Double, tracks: [Track])]
    private let scale: Float
    /// Sub-agents are smaller, which may only turn out later.
    var small = false {
        didSet { if small != oldValue { node.simdScale = SIMD3(repeating: scale * (small ? 0.8 : 1)) } }
    }
    private var playing: [Playing] = []
    private var held = false
    /// Clips in the order they were first played. three.js keeps blending in
    /// that order, and blending turns is not the same in another.
    private var order: [String] = []
    public var clip: String? { playing.last?.clip }

    init(node: SCNNode, file: String, scale: Float, clips source: [String: OfficeClip]) throws {
        self.node = node
        self.scale = scale
        func find(_ name: String) throws -> SCNNode {
            guard let n = node.childNode(withName: name, recursively: true) else { throw OfficeAssetError.broken(file, "no bone \(name)") }
            return n
        }
        rightArm = try find("arm-right")
        let names = Set(source.values.flatMap { $0.tracks.map(\.bone) }).sorted()
        bones = try names.map { let n = try find($0); return Bone(node: n, turn: n.simdOrientation, place: n.simdPosition) }
        clips = try source.mapValues { clip in
            (clip.duration, try clip.tracks.map { t in
                guard clip.duration > 0, !t.times.isEmpty, t.values.count == t.times.count * (t.turns ? 4 : 3) else { throw OfficeAssetError.broken(file, "bad clip") }
                return Track(bone: names.firstIndex(of: t.bone)!, turns: t.turns, times: t.times, values: t.values)
            })
        }
    }

    /// As new, for whoever comes next.
    public func start(small: Bool) {
        self.small = small
        node.simdScale = SIMD3(repeating: scale * (small ? 0.8 : 1))
        playing = []
        order = []
        held = false
        for b in bones {
            b.node.simdOrientation = b.turn
            b.node.simdPosition = b.place
        }
    }

    /// Fades from the current clip to another. The same clip carries on.
    public func play(_ name: String, fade: Double = 0.25) {
        held = false
        guard clips[name] != nil, name != clip else { return }
        if !order.contains(name) { order.append(name) }
        playing.removeAll { $0.clip == name }
        if fade > 0 {
            if !playing.isEmpty {
                playing[playing.count - 1].weight = 1
                playing[playing.count - 1].fade = -Float(1 / fade)
            }
            playing.append(Playing(clip: name, weight: 0, fade: Float(1 / fade)))
        } else {
            playing = [Playing(clip: name)]
        }
    }

    /// Stays in the first frame of a clip: someone asleep.
    public func hold(_ name: String) {
        guard clips[name] != nil, !held || name != clip else { return }
        playing = [Playing(clip: name)]
        order = [name]
        held = true
        pose()
    }

    public func advance(_ dt: Double) {
        guard !held else { return }
        for i in playing.indices {
            playing[i].time += dt
            playing[i].weight = min(1, max(0, playing[i].weight + playing[i].fade * Float(dt)))
        }
        playing.removeAll { $0.fade < 0 && $0.weight <= 0 }
        pose()
    }

    private func pose() {
        var turns = [(sum: Float, value: simd_quatf)](repeating: (0, simd_quatf()), count: bones.count)
        var places = [(sum: Float, value: SIMD3<Float>)](repeating: (0, .zero), count: bones.count)
        for name in order {
            guard let p = playing.first(where: { $0.clip == name }), p.weight > 0, let clip = clips[name] else { continue }
            let time = Float(p.time.truncatingRemainder(dividingBy: clip.duration))
            for t in clip.tracks {
                let (a, b, k) = Self.span(t.times, time)
                if t.turns {
                    func at(_ i: Int) -> simd_quatf { simd_quatf(vector: SIMD4(t.values[i * 4], t.values[i * 4 + 1], t.values[i * 4 + 2], t.values[i * 4 + 3])) }
                    let v = simd_slerp(at(a), at(b), k), sum = turns[t.bone].sum + p.weight
                    turns[t.bone] = (sum, turns[t.bone].sum == 0 ? v : simd_slerp(turns[t.bone].value, v, p.weight / sum))
                } else {
                    func at(_ i: Int) -> SIMD3<Float> { SIMD3(t.values[i * 3], t.values[i * 3 + 1], t.values[i * 3 + 2]) }
                    let v = simd_mix(at(a), at(b), SIMD3(repeating: k)), sum = places[t.bone].sum + p.weight
                    places[t.bone] = (sum, places[t.bone].sum == 0 ? v : simd_mix(places[t.bone].value, v, SIMD3(repeating: p.weight / sum)))
                }
            }
        }
        // Whatever weight the clips leave over goes to the resting pose.
        for (i, b) in bones.enumerated() {
            let q = turns[i].sum >= 1 ? turns[i].value : turns[i].sum == 0 ? b.turn : simd_slerp(turns[i].value, b.turn, 1 - turns[i].sum)
            let v = places[i].sum >= 1 ? places[i].value : simd_mix(b.place, places[i].value, SIMD3(repeating: places[i].sum))
            if b.node.simdOrientation != q { b.node.simdOrientation = q }
            if b.node.simdPosition != v { b.node.simdPosition = v }
        }
    }

    private static func span(_ times: [Float], _ t: Float) -> (Int, Int, Float) {
        guard let next = times.firstIndex(where: { $0 > t }) else { return (times.count - 1, times.count - 1, 0) }
        guard next > 0 else { return (0, 0, 0) }
        return (next - 1, next, (t - times[next - 1]) / (times[next] - times[next - 1]))
    }
}
