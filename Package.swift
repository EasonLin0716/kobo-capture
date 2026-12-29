// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "kobo-capture",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "kobo-capture", targets: ["KoboCapture"])],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.5.0")
    ],
    targets: [
        .executableTarget(name: "KoboCapture", dependencies: [
            .product(name: "ArgumentParser", package: "swift-argument-parser")
        ]),
        .testTarget(name: "KoboCaptureTests", dependencies: ["KoboCapture"])
    ]
)
