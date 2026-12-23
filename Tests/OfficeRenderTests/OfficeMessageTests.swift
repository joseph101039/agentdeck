import Foundation
import Testing
@testable import OfficeRender

@Suite struct OfficeMessageTests {
    private func parse(_ json: String) throws -> (generation: Int, message: OfficeMessage)? {
        OfficeMessage.parse(try JSONSerialization.jsonObject(with: Data(json.utf8)))
    }

    @Test(arguments: [
        (#""type":"mount""#, OfficeMessage.mount),
        (#""type":"unmount""#, .unmount),
        (##""type":"layout","x":1,"y":2,"w":3,"h":4.5,"radius":-6,"page":"rgb(1,2,3)","panel":"#fff","dark":true"##, .layout(box: CGRect(x: 1, y: 2, width: 3, height: 4.5), radius: 0, page: "rgb(1,2,3)", panel: "#fff", dark: true)),
        (#""type":"sessions","json":"[]""#, .sessions("[]")),
        (#""type":"options","showAgent":false,"offDuty":"休息中""#, .options(showAgent: false, offDuty: "休息中")),
        (#""type":"hold","key":null"#, .hold(nil)),
        (#""type":"hold","key":"claude:1""#, .hold("claude:1")),
        (#""type":"visible","on":false"#, .visible(false)),
        (#""type":"pointer","kind":"down","x":-5,"y":7,"pans":true"#, .pointer(.down, CGPoint(x: -5, y: 7), pans: true, clicks: false)),
        (#""type":"pointer","kind":"up","x":1,"y":2,"clicks":true"#, .pointer(.up, CGPoint(x: 1, y: 2), pans: false, clicks: true)),
        (#""type":"wheel","x":1,"y":2,"dy":-30"#, .wheel(CGPoint(x: 1, y: 2), -30)),
    ]) func readsWhatThePagePosts(_ fields: String, _ want: OfficeMessage) throws {
        let got = try parse("{\"gen\":7,\(fields)}")
        #expect(got?.generation == 7)
        #expect(got?.message == want)
    }

    @Test(arguments: [
        #"[]"#, #""mount""#, #"{"type":"mount"}"#, #"{"gen":"1","type":"mount"}"#, #"{"gen":1}"#, #"{"gen":1.5,"type":"mount"}"#, #"{"gen":1,"type":"quit"}"#,
        #"{"gen":1,"type":"layout","x":1,"y":2,"w":-3,"h":4,"page":"","panel":"","dark":true}"#,
        #"{"gen":1,"type":"layout","x":1,"y":2,"w":1e9,"h":4,"page":"","panel":"","dark":true}"#,
        #"{"gen":1,"type":"layout","x":1,"y":2,"w":3,"h":4,"page":"","dark":true}"#,
        #"{"gen":1,"type":"sessions","json":[]}"#, #"{"gen":1,"type":"options","showAgent":true}"#, #"{"gen":1,"type":"hold"}"#, #"{"gen":1,"type":"hold","key":3}"#,
        #"{"gen":1,"type":"visible"}"#, #"{"gen":1,"type":"pointer","kind":"click","x":1,"y":2}"#, #"{"gen":1,"type":"pointer","kind":"down","x":1}"#, #"{"gen":1,"type":"wheel","x":1,"y":2}"#,
    ]) func ignoresAnythingElse(_ json: String) throws {
        let body = try JSONSerialization.jsonObject(with: Data(json.utf8), options: .fragmentsAllowed)
        #expect(OfficeMessage.parse(body) == nil)
    }

    @Test func numbersMustBeFinite() {
        #expect(OfficeMessage.parse(["gen": 1, "type": "wheel", "x": Double.nan, "y": 1, "dy": 1] as [String: Any]) == nil)
        #expect(OfficeMessage.parse(["gen": 1, "type": "wheel", "x": 1, "y": 1, "dy": Double.infinity] as [String: Any]) == nil)
    }
}
