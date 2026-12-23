// swift-tools-version: 6.0
import PackageDescription

// A package of its own so that GLTFKit2 stays out of the app.
let package = Package(
    name: "office-baker",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(name: "AgentDeck", path: "../.."),
        .package(url: "https://github.com/warrenm/GLTFKit2", exact: "0.5.17"),
    ],
    targets: [
        .executableTarget(name: "office-baker", dependencies: ["GLTFKit2", .product(name: "OfficeRender", package: "AgentDeck")]),
    ]
)
