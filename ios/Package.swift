// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "VideoChatPoCCore",
    platforms: [.macOS(.v14)],
    products: [.library(name: "VideoChatPoCCore", targets: ["VideoChatPoCCore"])],
    targets: [
        .target(name: "VideoChatPoCCore", path: "VideoChatPoC/Core"),
        .testTarget(name: "VideoChatPoCCoreTests", dependencies: ["VideoChatPoCCore"], path: "Tests"),
    ]
)
