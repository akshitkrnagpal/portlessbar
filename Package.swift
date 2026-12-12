// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PortlessBar",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "PortlessBar", targets: ["PortlessBar"])],
    dependencies: [.package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.0")],
    targets: [
        .executableTarget(
            name: "PortlessBar",
            dependencies: [.product(name: "Sparkle", package: "Sparkle")],
            // SwiftPM omits @loader_path when an executable only links binary frameworks.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@loader_path"])]
        ),
        .testTarget(name: "PortlessBarTests", dependencies: ["PortlessBar"])
    ]
)
