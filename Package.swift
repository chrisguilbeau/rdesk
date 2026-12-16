// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "rdesk",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "CVirtualDisplay", path: "Sources/CVirtualDisplay"),
        .executableTarget(name: "rdesk", dependencies: ["CVirtualDisplay"], path: "Sources/rdesk"),
    ]
)
