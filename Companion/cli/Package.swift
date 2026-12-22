// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "aidokuctl",
    platforms: [.macOS(.v13)],
    dependencies: [
        // keep in step with the revision the app uses (Aidoku.xcodeproj)
        .package(url: "https://github.com/Aidoku/AidokuRunner", revision: "2ed3f0d395be0c3ee9ebe238e2ffcead0094613f"),
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0"),
        .package(url: "https://github.com/weichsel/ZIPFoundation.git", from: "0.9.19")
    ],
    targets: [
        .executableTarget(
            name: "aidokuctl",
            dependencies: [
                "AidokuRunner",
                "ZIPFoundation",
                .product(name: "ArgumentParser", package: "swift-argument-parser")
            ]
        ),
        .testTarget(name: "aidokuctlTests", dependencies: ["aidokuctl"])
    ]
)
