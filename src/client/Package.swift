// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Atlas",
    platforms: [
        .macOS(.v14)
    ],
    targets: [
        .executableTarget(
            name: "atlas",
            resources: [
                .copy("resources")
            ]
        ),
        // Run with ./test.sh (it adds the flags swift-testing needs when only
        // the Command Line Tools are installed).
        .testTarget(
            name: "atlasTests",
            dependencies: ["atlas"]
        ),
    ]
)
