// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "ClipGrade",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "ClipGrade",
            path: "Sources/ClipGrade",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
