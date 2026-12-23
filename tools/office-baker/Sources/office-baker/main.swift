// Turns the output of whatsmyagentdoing/scripts/export-rooms.cjs into the
// SceneKit files the app ships, and checks them.
//   office-baker bake  <export dir> <new assets dir>
//   office-baker check <assets dir> <export dir> <picture dir>
// Window.swift, Looks.swift, Input.swift and Soak.swift have more, for the
// running office.
import Foundation

let args = CommandLine.arguments.dropFirst().map { $0 }
func dir(_ i: Int) -> URL { URL(fileURLWithPath: args[i], isDirectory: true) }
do {
    switch (args.first, args.count) {
    case ("bake", 3): try bake(dir(1), to: dir(2))
    case ("check", 4): try check(dir(1), against: dir(2), pictures: dir(3))
    case ("soak", 3...4): try soak(assets: dir(1), office: dir(2), minutes: args.count > 3 ? Double(args[3]) ?? 60 : 60)
    case ("window", 5):
        runWindow { try await WindowRun(url: URL(string: args[1])!, assets: dir(2), office: dir(3), native: true).check(dir(4)) }
    case ("looks", 5):
        runWindow { try await WindowRun(url: URL(string: args[1])!, assets: dir(2), office: dir(3), native: true).looks(dir(4)) }
    case ("input", 4):
        runWindow {
            @MainActor func run(_ native: Bool) -> WindowRun { WindowRun(url: URL(string: args[1])!, assets: dir(2), office: dir(3), native: native) }
            try await run(true).input(run(false))
        }
    case ("cpu", 6...8):
        runWindow { try await WindowRun(url: URL(string: args[1])!, assets: dir(2), office: dir(3), native: args[4] == "native").cpu(web: args[4] != "native", walk: args[5] == "walk", rounds: args.count > 6 ? Int(args[6]) ?? 3 : 3, seconds: args.count > 7 ? Double(args[7]) ?? 20 : 20) }
    default: throw Failure("usage: office-baker bake <export dir> <new assets dir> | check <assets dir> <export dir> <picture dir>")
    }
} catch {
    FileHandle.standardError.write(Data("office-baker: \(error)\n".utf8))
    exit(1)
}
