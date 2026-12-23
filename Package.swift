// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AgentDeck",
    platforms: [.macOS(.v14)],
    // tools/office-baker checks its output with the app's own loader.
    products: [.library(name: "OfficeRender", targets: ["OfficeRender"])],
    targets: [
        .target(name: "AgentDeckCore"),
        .executableTarget(name: "agentdeck-hook", dependencies: ["AgentDeckCore"]),
        .executableTarget(name: "AgentDeck", dependencies: ["AgentDeckCore", "OfficeRender"]),
        .target(name: "OfficeRender"),
        .testTarget(name: "AgentDeckCoreTests", dependencies: ["AgentDeckCore"]),
        .testTarget(name: "OfficeRenderTests", dependencies: ["OfficeRender"]),
    ]
)
