import AppKit
import GLTFKit2
import OfficeRender
import SceneKit

func bake(_ from: URL, to out: URL) throws {
    let export = try decode(Export.self, from.appendingPathComponent("export.json"))
    let fm = FileManager.default
    if fm.fileExists(atPath: out.path), try !fm.contentsOfDirectory(atPath: out.path).isEmpty { throw Failure("\(out.path) is not empty") }
    try fm.createDirectory(at: out, withIntermediateDirectories: true)
    var total = 0
    let rooms = try export.rooms.map { name in
        let room = try decode(RoomExport.self, from.appendingPathComponent("\(name).json"))
        total += try write(build(room), name, out)
        var info = room.manifest
        info.lights = room.lights
        return info
    }
    let people = try export.characters.map { person in
        total += try write(character(from.appendingPathComponent("characters/\(person.file).glb")), person.file, out)
        total += try pack(JSONEncoder().encode(person.clips), "\(person.file).clips", out)
        return OfficeManifest.Character(file: person.file, scale: person.scale)
    }
    let enc = JSONEncoder()
    enc.outputFormatting = [.sortedKeys, .prettyPrinted]
    // Written last: a folder without it is an unfinished bake.
    try enc.encode(OfficeManifest(sources: export.sources, rooms: rooms, characters: people)).write(to: out.appendingPathComponent("manifest.json"))
    print("\(rooms.count) rooms, \(people.count) characters, \(total / 1024) KB")
}

private func write(_ node: SCNNode, _ name: String, _ out: URL) throws -> Int {
    let scene = SCNScene()
    scene.rootNode.addChildNode(node)
    let raw = FileManager.default.temporaryDirectory.appendingPathComponent("office-baker-\(getpid())-\(name).scn")
    defer { try? FileManager.default.removeItem(at: raw) }
    guard scene.write(to: raw, options: nil, delegate: nil, progressHandler: nil) else { throw Failure("cannot write \(name)") }
    return try pack(Data(contentsOf: raw), "\(name).scn", out)
}

private func pack(_ data: Data, _ name: String, _ out: URL) throws -> Int {
    let packed = try (data as NSData).compressed(using: .lzfse) as Data
    try packed.write(to: out.appendingPathComponent("\(name).lzfse"))
    print("\(name): \(data.count / 1024) KB, packed \(packed.count / 1024) KB")
    return packed.count
}

private func build(_ room: RoomExport) throws -> SCNNode {
    let root = SCNNode()
    root.name = room.manifest.file
    let pictures = try room.textures.map { data in
        guard let image = NSImage(data: data) else { throw Failure("unreadable texture") }
        return image
    }
    var groups: [String: SCNNode] = [:]
    for m in room.meshes {
        let count = m.pos.count / 12
        func floats(_ d: Data, _ s: SCNGeometrySource.Semantic, _ n: Int) -> SCNGeometrySource {
            SCNGeometrySource(data: d, semantic: s, vectorCount: count, usesFloatComponents: true, componentsPerVector: n, bytesPerComponent: 4, dataOffset: 0, dataStride: n * 4)
        }
        var sources = [floats(m.pos, .vertex, 3), floats(m.nor, .normal, 3)]
        if m.map >= 0 { sources.append(floats(m.uv, .texcoord, 2)) }
        let g = SCNGeometry(sources: sources, elements: [SCNGeometryElement(data: m.idx, primitiveType: .triangles, primitiveCount: m.idx.count / 12, bytesPerIndex: 4)])
        let k = SCNMaterial()
        k.lightingModel = m.unlit == true ? .constant : .physicallyBased
        if m.map >= 0 {
            guard m.opacity == 1 else { throw Failure("a see-through material with a picture is not supported") }
            k.diffuse.contents = pictures[m.map]
            k.diffuse.wrapS = .repeat
            k.diffuse.wrapT = .repeat
            k.diffuse.mipFilter = .linear
            k.multiply.contents = OfficeColor.linear(m.color)
        } else {
            k.diffuse.contents = OfficeColor.linear(m.color, alpha: m.opacity)
        }
        k.roughness.contents = NSNumber(value: m.rough)
        k.metalness.contents = NSNumber(value: m.metal)
        k.emission.contents = OfficeColor.linear(m.emissive.map { $0 * m.glow })
        k.isDoubleSided = m.doubleSided
        if m.opacity < 1 {
            k.writesToDepthBuffer = false
            k.transparencyMode = .aOne
            k.blendMode = .alpha
        }
        g.materials = [k]
        let n = SCNNode(geometry: g)
        n.name = m.name.isEmpty ? nil : m.name
        n.castsShadow = m.cast
        n.isHidden = m.hidden
        guard !m.group.isEmpty else { root.addChildNode(n); continue }
        let parent = groups[m.group] ?? {
            let p = SCNNode()
            p.name = m.group
            p.simdPosition = SIMD3(m.origin[0], m.origin[1], m.origin[2])
            root.addChildNode(p)
            groups[m.group] = p
            return p
        }()
        parent.addChildNode(n)
    }
    return root
}

private func character(_ url: URL) throws -> SCNNode {
    let source = GLTFSCNSceneSource(asset: try GLTFAsset(url: url)), node = SCNNode()
    guard let scene = source.defaultScene else { throw Failure("\(url.lastPathComponent) has no scene") }
    node.name = url.deletingPathExtension().lastPathComponent
    for child in scene.rootNode.childNodes { node.addChildNode(child) }
    node.enumerateHierarchy { n, _ in if n.geometry != nil { n.castsShadow = true } }
    return node
}
