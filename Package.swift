// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "VideoEditor",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "VideoEditorMac", targets: ["VideoEditorMac"])
    ],
    targets: [
        .executableTarget(
            name: "VideoEditorMac",
            resources: [
                .copy("Resources")
            ]
        )
    ]
)
