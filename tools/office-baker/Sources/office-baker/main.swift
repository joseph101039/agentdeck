// Turns the output of whatsmyagentdoing/scripts/export-rooms.cjs into the
// SceneKit files the app ships, and checks them.
//   office-baker bake  <export dir> <new assets dir>
//   office-baker check <assets dir> <export dir> <picture dir>
import Foundation

let args = CommandLine.arguments.dropFirst().map { $0 }
func dir(_ i: Int) -> URL { URL(fileURLWithPath: args[i], isDirectory: true) }
do {
    switch (args.first, args.count) {
    case ("bake", 3): try bake(dir(1), to: dir(2))
    case ("check", 4): try check(dir(1), against: dir(2), pictures: dir(3))
    default: throw Failure("usage: office-baker bake <export dir> <new assets dir> | check <assets dir> <export dir> <picture dir>")
    }
} catch {
    FileHandle.standardError.write(Data("office-baker: \(error)\n".utf8))
    exit(1)
}
