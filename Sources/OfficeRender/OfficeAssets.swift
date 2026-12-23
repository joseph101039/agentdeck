import CryptoKit
import Foundation
import SceneKit

/// What tools/office-baker wrote next to the baked files.
public struct OfficeManifest: Codable, Sendable {
    public struct Parts: Codable, Sendable, Equatable {
        public var screens, leds, rods, windows: Int
        public var arcade, ball, cover, lamp: Bool
    }
    public struct Lamp: Codable, Sendable {
        /// "booth" is always on, "lamp" only at night.
        public var name: String
        public var at, color: [Float]
        public var intensity, distance: Float
    }
    public struct Room: Codable, Sendable {
        /// Names the floor plan and colours this room was baked from; see
        /// NativeSim.planCode in office-native-sim.js.
        public var code, file: String
        public var dark: Bool
        public var pods: Int
        public var W, D: Float
        /// Height to sit at, by the plan's desk and place order. 0: nobody
        /// sits there.
        public var desks, pois: [Float]
        public var parts: Parts
        public var lights: [Lamp]?
    }
    public struct Character: Codable, Sendable {
        public var file: String
        /// Brings the model to the office's standing height.
        public var scale: Float
        public init(file: String, scale: Float) { self.file = file; self.scale = scale }
    }
    public static let format = 1
    public var format: Int
    /// Hashes of everything the files were baked from.
    public var sources: [String: String]
    public var rooms: [Room]
    /// In the order the office picks them: a person's hash modulo the count.
    public var characters: [Character]

    public init(sources: [String: String], rooms: [Room], characters: [Character]) {
        format = Self.format
        self.sources = sources
        self.rooms = rooms
        self.characters = characters
    }
}

public enum OfficeAssetError: Error, CustomStringConvertible {
    case missing(String), broken(String, String)
    public var description: String {
        switch self {
        case .missing(let what): "no baked \(what)"
        case .broken(let file, let why): "\(file): \(why)"
        }
    }
}

/// A baked room with the parts the app moves or recolours picked out.
public final class OfficeRoom {
    public let info: OfficeManifest.Room
    public let node: SCNNode
    public let screens, leds, windows: [SCNMaterial]
    public let rods: [SCNNode]
    let rodHomes: [SIMD3<Float>]
    public let arcade: SCNMaterial?
    public let ball, cover: SCNNode?

    init(info: OfficeManifest.Room, node: SCNNode) throws {
        self.info = info
        self.node = node
        func part(_ name: String) throws -> SCNNode {
            guard let n = node.childNode(withName: name, recursively: true) else { throw OfficeAssetError.broken(info.file, "no part \(name)") }
            return n
        }
        func material(_ name: String) throws -> SCNMaterial {
            guard let m = try part(name).geometry?.firstMaterial else { throw OfficeAssetError.broken(info.file, "\(name) has no material") }
            return m
        }
        let p = info.parts
        screens = try (0..<p.screens).map { try material("screen-\($0)") }
        leds = try (0..<p.leds).map { try material("led-\($0)") }
        windows = try (0..<p.windows).map { try material("window-\($0)") }
        rods = try (0..<p.rods).map { try part("rod-\($0)") }
        rodHomes = rods.map(\.simdPosition)
        arcade = p.arcade ? try material("arcade") : nil
        ball = p.ball ? try part("ball") : nil
        cover = p.cover ? try part("cover") : nil
    }
}

/// Reads the baked office. Not thread safe: use it from the render queue.
public final class OfficeAssets {
    public let manifest: OfficeManifest
    private let folder: URL
    private var characters: [Int: (data: Data, clips: [String: OfficeClip], picture: Any?)] = [:]

    public init(folder: URL) throws {
        self.folder = folder
        let url = folder.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: url) else { throw OfficeAssetError.missing("manifest") }
        manifest = try JSONDecoder().decode(OfficeManifest.self, from: data)
        guard manifest.format == OfficeManifest.format else { throw OfficeAssetError.broken("manifest.json", "format \(manifest.format)") }
        guard !manifest.characters.isEmpty else { throw OfficeAssetError.missing("characters") }
    }

    public static func hash(_ file: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: file)).map { String(format: "%02x", $0) }.joined()
    }

    /// Rooms are only right for the office.js they were measured with.
    func check(office: URL) throws {
        for file in ["public/office.js", "public/office-native-sim.js"] where try Self.hash(office.appendingPathComponent(file)) != manifest.sources[file] {
            throw OfficeAssetError.broken("manifest.json", "baked from another \(file)")
        }
    }

    public func hasRoom(_ code: String) -> Bool { manifest.rooms.contains { $0.code == code } }

    public func room(_ code: String) throws -> OfficeRoom {
        guard let info = manifest.rooms.first(where: { $0.code == code }) else { throw OfficeAssetError.missing("room \(code)") }
        let node = try Self.root(of: Self.scene(unpack("\(info.file).scn"), info.file))
        // One picture per material would be uploaded once per material.
        var pictures: [Data: Any] = [:]
        node.enumerateHierarchy { n, _ in
            for m in n.geometry?.materials ?? [] {
                guard let contents = m.diffuse.contents, let key = Self.pictureKey(contents) else { continue }
                if let same = pictures[key] { m.diffuse.contents = same } else { pictures[key] = contents }
            }
        }
        OfficeFinish.apply(node)
        return try OfficeRoom(info: info, node: node)
    }

    /// `look` is NativeSim's index into the character list.
    public func body(look: Int, small: Bool = false) throws -> OfficeBody {
        let info = manifest.characters[look % manifest.characters.count]
        let had = characters[look]
        let data = try had?.data ?? unpack("\(info.file).scn")
        let clips = try had?.clips ?? JSONDecoder().decode([String: OfficeClip].self, from: unpack("\(info.file).clips"))
        // Read again for every person: a cloned node would keep following the
        // bones of the one it was cloned from.
        let node = try Self.root(of: Self.scene(data, info.file))
        var picture = had?.picture
        node.enumerateHierarchy { n, _ in
            for m in n.geometry?.materials ?? [] {
                if let picture { m.diffuse.contents = picture } else { picture = m.diffuse.contents }
            }
        }
        OfficeFinish.apply(node)
        if had == nil { characters[look] = (data, clips, picture) }
        let body = try OfficeBody(node: node, file: info.file, scale: info.scale, clips: clips)
        body.start(small: small)
        return body
    }

    private func unpack(_ file: String) throws -> Data {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("\(file).lzfse")) else { throw OfficeAssetError.missing(file) }
        do { return try (data as NSData).decompressed(using: .lzfse) as Data } catch { throw OfficeAssetError.broken(file, "cannot be unpacked") }
    }

    private static func scene(_ data: Data, _ file: String) throws -> SCNScene {
        guard let scene = SCNSceneSource(data: data)?.scene() else { throw OfficeAssetError.broken(file, "not a scene") }
        return scene
    }

    private static func root(of scene: SCNScene) throws -> SCNNode {
        guard let node = scene.rootNode.childNodes.first else { throw OfficeAssetError.broken("scene", "empty") }
        node.removeFromParentNode()
        return node
    }

    private static func pictureKey(_ contents: Any) -> Data? {
        if let data = contents as? Data { return data }
        if let image = contents as? NSImage { return image.tiffRepresentation }
        return nil
    }
}
