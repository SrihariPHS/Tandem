// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Tandem",
    platforms: [.macOS("15.0")],
    products: [
        .executable(name: "Tandem", targets: ["Tandem"]),
        .executable(name: "tandemctl", targets: ["TandemCLI"])
    ],
    targets: [
        .target(name: "MotoMirrorCore"),
        .target(name: "MacStream"),
        .target(name: "PhoneStream", dependencies: ["MacStream", "MotoMirrorCore"]),
        .executableTarget(name: "TandemCLI", dependencies: ["MotoMirrorCore"]),
        .executableTarget(name: "Tandem", dependencies: ["MotoMirrorCore", "MacStream", "PhoneStream"]),
        .testTarget(name: "TandemTests", dependencies: ["Tandem"]),
        .testTarget(name: "MotoMirrorCoreTests", dependencies: ["MotoMirrorCore"]),
        .testTarget(name: "MacStreamTests", dependencies: ["MacStream"]),
        .testTarget(name: "PhoneStreamTests", dependencies: ["PhoneStream"])
    ]
)
