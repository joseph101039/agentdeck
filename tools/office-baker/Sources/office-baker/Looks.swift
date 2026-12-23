import AppKit
@_spi(Testing) import OfficeRender
import WebKit

///   looks <url> <assets dir> <office dir> <picture dir>
/// Takes the same page through the same states twice, drawn by the app and by
/// the browser, with one frozen team list. Pictures are saved side by side.
extension WindowRun {
    private func click(_ view: String) async {
        _ = await js("document.querySelector('#viewSeg button[data-v=\"\(view)\"]').click();0")
        await wait(0.6)
    }

    /// Everything the page has running by itself: intervals and animation
    /// frames asked for in half a second.
    private static let counter = """
    { const on = new Set(), si = window.setInterval, ci = window.clearInterval, raf = window.requestAnimationFrame;
      window.__raf = 0; window.__intervals = () => on.size;
      window.setInterval = (...a) => { const id = si(...a); on.add(id); return id; };
      window.clearInterval = (id) => { on.delete(id); ci(id); };
      window.requestAnimationFrame = (f) => { window.__raf++; return raf(f); }; }
    """
    private func running() async -> (intervals: Int, frames: Int) {
        _ = await js("window.__raf=0")
        await wait(0.5)
        return (Int(await js("__intervals()")) ?? -1, Int(await js("__raf")) ?? -1)
    }

    func looks(_ dir: URL) async throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var bad = 0, team = "", pictures: [String: NSBitmapImageRep] = [:]
        func expect(_ ok: Bool, _ what: String) { print(ok ? "PASS" : "FAIL", what); if !ok { bad += 1 } }

        for native in [true, false] {
            let who = native ? "app" : "browser", kind = native ? "native:office" : "high:office"
            allow(native)
            page.configuration.userContentController.addUserScript(WKUserScript(source: Self.counter, injectionTime: .atDocumentStart, forMainFrameOnly: true))
            _ = try await open()
            if team.isEmpty { team = await js("JSON.stringify({...state.data,sessions:__team(state.data.sessions)})") }
            let page = "window.__show=onData;onData=()=>{};window.__full=\(team)"
            _ = await js("\(page);__show(__full);0")
            await wait(3)
            func keep(_ name: String) async throws { pictures["\(name) \(who)"] = try await shot("\(name)-\(who)", dir) }
            func drawn() -> Int { host.report()?.frames ?? -1 }

            try await keep("office")
            let before = await running()
            _ = await js("setFocus(true);0")
            await wait(1.2)
            try await keep("focus")
            if native {
                let area = host.view.convert(host.view.bounds, to: nil).size, box = await rect(), hits = host.hitAreas()
                expect(box.width > area.width - 4 && box.height > area.height - 4, "focus: the office fills the window (\(Int(box.width))×\(Int(box.height)))")
                let there = hits.filter { CGRect(origin: .zero, size: box.size).contains(CGPoint(x: $0.rect.midX, y: $0.rect.midY)) }
                expect(hits.count >= 12 && there.count == hits.count, "focus: everyone can be pointed at (\(there.count) of \(hits.count) areas inside)")
            }
            _ = await js("__show({...__full,sessions:[]});0")
            await wait(1.2)
            try await keep("focus-empty")
            _ = await js("setFocus(false);0")
            await wait(0.6)
            let none = drawn()
            try await keep("empty")
            if native { expect(none > 0 && drawn() == none, "nobody there: no drawing") }
            _ = await js("__show(__full);0")
            await wait(1)
            if native { expect(drawn() > none && none > 0, "somebody comes: the same office draws again") }

            for view in ["guide", "list"] {
                await click(view)
                let still = drawn()
                try await keep(view)
                if native { expect(still > 0 && drawn() == still, "\(view): no drawing") }
            }
            let before2 = drawn()
            await click("office")
            if native { expect(drawn() > before2, "back in the office: the same one draws again") }
            for turn in 1...2 {
                _ = await js("state.scene='cafe';makeOffice();0")
                try await until("the cafe", 20, "\(settled)&&officeKind==='high:cafe'")
                if native {
                    let gl = await js("document.querySelectorAll('#office canvas').length"), see = await js("document.documentElement.classList.contains('native-office')")
                    expect(host.report() == nil && gl != "0" && see == "0", "cafe \(turn): the browser draws, the app is gone")
                }
                if turn == 1 { await wait(1); try await keep("cafe") }
                _ = await js("state.quality='mid';makeOffice();0")
                try await until("2D", 10, "\(settled)&&officeKind==='mid'")
                if native { expect(host.report() == nil, "2D \(turn): the app is gone") }
                _ = await js("state.quality='high';state.scene='office';makeOffice();0")
                try await until("the office again", 20, "\(settled)&&officeKind==='\(kind)'")
            }
            await wait(1)
            try await keep("back")
            let after = await running()
            expect(before.intervals > 0 && before.frames >= 0 && after.intervals == before.intervals && after.frames <= before.frames + 2, "\(who): nothing left running after the tour (intervals \(before.intervals) → \(after.intervals), frames \(before.frames) → \(after.frames))")
        }

        // Who sits where is chance, and the labels go along (the recordings compare
        // those): with people in it only half of the picture has to match. The
        // plain pages may not differ at all but for a clock or two.
        for (name, half, most) in [("office", 3, 255), ("focus", 3, 255), ("focus-empty", 3, 20), ("empty", 0, 0), ("guide", 0, 0), ("list", 0, 0), ("back", 3, 255)] {
            guard let a = pictures["\(name) app"], let b = pictures["\(name) browser"] else { continue }
            let d = try difference(a, b)
            expect(d.half <= half && d.most <= most, "\(name): like the browser's (half within \(d.half), 9 in 10 within \(d.most))")
        }
        if bad > 0 { throw Failure("\(bad) checks failed") }
        print("all good")
    }

    /// Colours 0…255 apart: half of the pixels are closer than the first
    /// number, 9 in 10 than the second.
    private func difference(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep) throws -> (half: Int, most: Int) {
        func bytes(_ r: NSBitmapImageRep) throws -> [UInt8] {
            guard let image = r.cgImage else { throw Failure("no picture") }
            var out = [UInt8](repeating: 0, count: image.width * image.height * 4)
            let c = CGContext(data: &out, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            c?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return out
        }
        let x = try bytes(a), y = try bytes(b)
        guard x.count == y.count else { throw Failure("pictures of different sizes") }
        var counts = [Int](repeating: 0, count: 256)
        for i in stride(from: 0, to: x.count, by: 4) { counts[(0..<3).map { abs(Int(x[i + $0]) - Int(y[i + $0])) }.max()!] += 1 }
        func below(_ part: Double) -> Int {
            var n = 0
            return counts.firstIndex { n += $0; return Double(n) >= part * Double(x.count / 4) } ?? 255
        }
        return (below(0.5), below(0.9))
    }
}
