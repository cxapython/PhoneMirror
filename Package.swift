// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "PhoneMirror",
    platforms: [.macOS(.v13)],
    products: [.executable(name: "PhoneMirror", targets: ["PhoneMirror"])],
    targets: [
        .target(name: "MirrorCore"),
        .executableTarget(name: "PhoneMirror", dependencies: ["MirrorCore"]),
        .testTarget(name: "MirrorCoreTests", dependencies: ["MirrorCore"]),
        .testTarget(name: "PhoneMirrorTests", dependencies: ["PhoneMirror", "MirrorCore"])
    ]
)
