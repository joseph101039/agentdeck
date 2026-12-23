import CoreGraphics
import Foundation

/// What public/office-native.js posts. Anything malformed is nil.
enum OfficeMessage: Equatable {
    case mount, unmount
    case layout(box: CGRect, radius: Double, page: String, panel: String, dark: Bool)
    case sessions(String)
    case options(showAgent: Bool, offDuty: String)
    case hold(String?)
    case visible(Bool)
    case pointer(NativeOffice.Pointer, CGPoint, pans: Bool, clicks: Bool)
    case wheel(CGPoint, Double)

    static func parse(_ body: Any) -> (generation: Int, message: OfficeMessage)? {
        guard let m = body as? [String: Any], let type = m["type"] as? String, let gen = (m["gen"] as? NSNumber).flatMap({ Int(exactly: $0.doubleValue) }) else { return nil }
        func number(_ k: String) -> Double? { (m[k] as? NSNumber).map(\.doubleValue).flatMap { $0.isFinite && abs($0) < 1e6 ? $0 : nil } }
        var at: CGPoint? { number("x").flatMap { x in number("y").map { CGPoint(x: x, y: $0) } } }
        let message: OfficeMessage?
        switch type {
        case "mount": message = .mount
        case "unmount": message = .unmount
        case "layout":
            guard let at, let w = number("w"), let h = number("h"), w >= 0, h >= 0, let page = m["page"] as? String, let panel = m["panel"] as? String, let dark = m["dark"] as? Bool else { return nil }
            message = .layout(box: CGRect(origin: at, size: CGSize(width: w, height: h)), radius: max(0, number("radius") ?? 0), page: page, panel: panel, dark: dark)
        case "sessions": message = (m["json"] as? String).map { .sessions($0) }
        case "options": message = (m["showAgent"] as? Bool).flatMap { on in (m["offDuty"] as? String).map { .options(showAgent: on, offDuty: $0) } }
        case "hold": message = m["key"] is NSNull ? .hold(nil) : (m["key"] as? String).map { .hold($0) }
        case "visible": message = (m["on"] as? Bool).map { .visible($0) }
        case "pointer":
            guard let kind = (m["kind"] as? String).flatMap(NativeOffice.Pointer.init), let at else { return nil }
            let pans = m["pans"] as? Bool ?? false
            // Older pages do not say; there, whatever did not pan clicked.
            message = .pointer(kind, at, pans: pans, clicks: m["clicks"] as? Bool ?? !pans)
        case "wheel": message = at.flatMap { p in number("dy").map { .wheel(p, $0) } }
        default: message = nil
        }
        return message.map { (gen, $0) }
    }
}
