import AppKit
import CoreText
import IOSurface

/// Fonts and widths shared by measureText and the drawing, so the point where
/// office.js cuts a long name is the point where it is drawn.
final class CanvasText {
    private var fonts: [String: CTFont] = [:]

    func font(_ css: String) -> CTFont {
        if let f = fonts[css] { return f }
        let p = css.split(separator: " ", maxSplits: 2), bold = p.count > 2
        let w = bold ? Int(p[0]) ?? 400 : 400, px = CGFloat(Double((bold ? p[1] : p.first ?? "10px").dropLast(2)) ?? 10)
        let weight: NSFont.Weight = w >= 800 ? .heavy : w >= 700 ? .bold : w >= 600 ? .semibold : w >= 500 ? .medium : .regular
        let base = NSFont.systemFont(ofSize: px, weight: weight)
        let next = ["PingFang TC", "Apple Color Emoji"].map { NSFontDescriptor(fontAttributes: [.family: $0, .traits: [NSFontDescriptor.TraitKey.weight: weight]]) }
        let f = NSFont(descriptor: base.fontDescriptor.addingAttributes([.cascadeList: next]), size: px) ?? base
        fonts[css] = f
        return f
    }

    func line(_ s: String, _ css: String, _ color: CGColor?) -> CTLine {
        var a: [NSAttributedString.Key: Any] = [.init(kCTFontAttributeName as String): font(css)]
        if let color { a[.init(kCTForegroundColorAttributeName as String)] = color }
        return CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: a))
    }

    func width(_ s: String, _ css: String) -> Double { CTLineGetTypographicBounds(line(s, css, nil), nil, nil, nil) }
}

/// Draws what the shim's canvas wrote down. Every recording starts from a
/// canvas's initial state, so any one can be drawn alone.
final class LabelReplay {
    struct Failure: Error, CustomStringConvertible { let description: String }
    private struct State {
        var alpha = 1.0, fill = CGColor(gray: 0, alpha: 1), stroke = CGColor(gray: 0, alpha: 1), width = 1.0
        var font = "10px sans-serif", align = "start", baseline = "alphabetic"
    }
    /// Points. The point above the head sits at `head` from the top left.
    static let size = CGSize(width: 180, height: 90), head = CGPoint(x: 90, y: 82)
    private var colors: [String: CGColor] = [:]
    let text: CanvasText
    private let image: (String) -> CGImage?

    init(text: CanvasText, image: @escaping (String) -> CGImage?) {
        self.text = text
        self.image = image
    }

    /// A new surface each time, because the old one may still be on screen.
    /// Core Animation shows a surface as it is; a CGImage it would copy and
    /// colour-convert on the CPU at every change.
    func picture(_ ops: [[Any]], scale: CGFloat, size: CGSize = LabelReplay.size, origin: CGPoint = LabelReplay.head) throws -> IOSurface {
        let w = Int((size.width * scale).rounded()), h = Int((size.height * scale).rounded())
        guard let out = IOSurface(properties: [.width: w, .height: h, .bytesPerElement: 4, .pixelFormat: kCVPixelFormatType_32BGRA]) else { throw Failure(description: "no surface") }
        IOSurfaceSetValue(out, kIOSurfaceColorSpace, CGColorSpace.sRGB)
        out.lock(options: [], seed: nil)
        defer { out.unlock(options: [], seed: nil) }
        guard let c = CGContext(data: out.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: out.bytesPerRow, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { throw Failure(description: "no bitmap") }
        c.clear(CGRect(x: 0, y: 0, width: w, height: h))
        c.translateBy(x: 0, y: CGFloat(h))
        c.scaleBy(x: scale, y: -scale)
        c.translateBy(x: origin.x, y: origin.y)
        try draw(ops, in: c)
        c.flush()
        return out
    }

    /// `c` must be flipped (y down).
    func draw(_ ops: [[Any]], in c: CGContext) throws {
        var s = State(), stack: [State] = [], path = CGMutablePath()
        for op in ops {
            guard let name = op.first as? String else { throw Failure(description: "\(op)") }
            func n(_ i: Int) throws -> CGFloat {
                guard op.indices.contains(i), let v = op[i] as? NSNumber else { throw Failure(description: "\(op)") }
                return CGFloat(v.doubleValue)
            }
            func point(_ i: Int) throws -> CGPoint { CGPoint(x: try n(i), y: try n(i + 1)) }
            switch name {
            case "=":
                guard op.count == 3, let k = op[1] as? String else { throw Failure(description: "\(op)") }
                let word = op[2] as? String
                switch k {
                case "globalAlpha": s.alpha = Double(try n(2))
                case "fillStyle": s.fill = try color(word)
                case "strokeStyle": s.stroke = try color(word)
                case "lineWidth": s.width = Double(try n(2))
                case "font": s.font = word ?? s.font
                case "textAlign": s.align = word ?? s.align
                case "textBaseline": s.baseline = word ?? s.baseline
                case "imageSmoothingEnabled", "imageSmoothingQuality": break
                default: throw Failure(description: "set \(k)")
                }
            case "save": stack.append(s)
            case "restore": if let p = stack.popLast() { s = p }
            case "beginPath": path = CGMutablePath()
            case "closePath": if !path.isEmpty { path.closeSubpath() }
            case "moveTo": path.move(to: try point(1))
            case "lineTo": path.addLine(to: try point(1))
            case "arc": path.addArc(center: try point(1), radius: try n(3), startAngle: try n(4), endAngle: try n(5), clockwise: op.count > 6 && (op[6] as? Bool ?? false))
            case "arcTo": path.addArc(tangent1End: try point(1), tangent2End: try point(3), radius: try n(5))
            case "fill":
                c.setAlpha(s.alpha)
                c.setFillColor(s.fill)
                c.addPath(path)
                c.fillPath()
            case "stroke":
                c.setAlpha(s.alpha)
                c.setStrokeColor(s.stroke)
                c.setLineWidth(s.width)
                c.setMiterLimit(10)
                c.addPath(path)
                c.strokePath()
            case "fillText":
                let line = text.line(op.count > 1 ? op[1] as? String ?? "" : "", s.font, s.fill), f = text.font(s.font)
                var at = try point(2)
                let w = CTLineGetTypographicBounds(line, nil, nil, nil)
                if s.align == "center" { at.x -= w / 2 } else if s.align == "right" || s.align == "end" { at.x -= w }
                if s.baseline == "middle" { at.y += (CTFontGetAscent(f) - CTFontGetDescent(f)) / 2 } else if s.baseline != "alphabetic" { throw Failure(description: "textBaseline \(s.baseline)") }
                c.saveGState()
                c.setAlpha(s.alpha)
                c.textMatrix = .identity
                c.translateBy(x: at.x, y: at.y)
                c.scaleBy(x: 1, y: -1)
                c.textPosition = .zero
                CTLineDraw(line, c)
                c.restoreGState()
            case "drawImage":
                guard op.count == 6, let i = image(op[1] as? String ?? "") else { throw Failure(description: "drawImage \(op)") }
                let box = CGRect(origin: try point(2), size: CGSize(width: try n(4), height: try n(5)))
                c.saveGState()
                c.setAlpha(s.alpha)
                c.interpolationQuality = .high
                c.translateBy(x: box.minX, y: box.maxY)
                c.scaleBy(x: 1, y: -1)
                c.draw(i, in: CGRect(origin: .zero, size: box.size))
                c.restoreGState()
            default: throw Failure(description: name)
            }
        }
    }

    private func color(_ css: String?) throws -> CGColor {
        guard let css else { throw Failure(description: "colour") }
        if let c = colors[css] { return c }
        guard let c = OfficeColor.css(css) else { throw Failure(description: "colour \(css)") }
        colors[css] = c
        return c
    }
}

extension OfficeColor {
    /// #rgb, #rgba, #rrggbb, #rrggbbaa, rgb() and rgba().
    static func css(_ css: String) -> CGColor? {
        var v: [Double] = []
        if css.hasPrefix("#") {
            var h = Array(css.dropFirst())
            if h.count <= 4 { h = h.flatMap { [$0, $0] } }
            if h.count == 6 || h.count == 8 { v = stride(from: 0, to: h.count, by: 2).compactMap { Int(String(h[$0...$0 + 1]), radix: 16).map { Double($0) / 255 } } }
        } else if css.hasPrefix("rgb"), css.hasSuffix(")") {
            v = css.drop { $0 != "(" }.dropFirst().dropLast().split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            for i in 0..<min(3, v.count) { v[i] /= 255 }
        }
        if v.count == 3 { v.append(1) }
        return v.count == 4 ? CGColor(srgbRed: v[0], green: v[1], blue: v[2], alpha: v[3]) : nil
    }
}

/// Brand icons, read from the office folder the server serves.
final class OfficeBadges {
    private var cache: [String: CGImage] = [:]
    private let folder: URL
    init(folder: URL) { self.folder = folder }

    func image(_ src: String) -> CGImage? {
        if let c = cache[src] { return c }
        guard !src.contains(".."), let i = NSImage(contentsOf: folder.appendingPathComponent(src)), i.size.width > 0,
              let c = CGContext(data: nil, width: 72, height: 72, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
        i.draw(in: NSRect(x: 0, y: 0, width: 72, height: 72))
        NSGraphicsContext.restoreGraphicsState()
        let out = c.makeImage()
        cache[src] = out
        return out
    }
}
