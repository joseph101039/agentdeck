import Foundation
import OfficeRender

/// What whatsmyagentdoing/scripts/export-rooms.cjs writes.
struct Export: Decodable {
    struct Step: Decodable { let clip: String; let dt: Double; let bones: [String: [Float]] }
    struct Person: Decodable { let file: String; let scale: Float; let clips: [String: OfficeClip]; let run: [Step] }
    let rooms: [String]
    let characters: [Person]
    let sources: [String: String]
}

struct RoomExport: Decodable {
    struct Mesh: Decodable {
        let name, group: String
        let pos, nor, uv, idx: Data
        let color, emissive, origin: [Float]
        let glow, rough, metal, opacity: Float
        let map: Int
        let doubleSided, cast, hidden: Bool
        let unlit: Bool?
    }
    struct Camera: Decodable { let m: [Float]; let left, right, top, bottom, zoom: Float }
    let manifest: OfficeManifest.Room
    let meshes: [Mesh]
    let textures: [Data]
    let lights: [OfficeManifest.Lamp]
    struct Seats: Decodable { let desks, pois: [[Float]] }
    let seats: Seats
    let camera: Camera
}

func decode<T: Decodable>(_ type: T.Type, _ url: URL) throws -> T {
    let d = JSONDecoder()
    d.dataDecodingStrategy = .base64
    return try d.decode(type, from: Data(contentsOf: url))
}

struct Failure: Error, CustomStringConvertible { let description: String; init(_ s: String) { description = s } }
