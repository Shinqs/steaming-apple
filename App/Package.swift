// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SteamingApple",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "SteamingApple",
            path: "Sources",
            linkerSettings: [.linkedFramework("Virtualization"), .linkedFramework("MetalKit"), .linkedFramework("AVFAudio")]
        )
    ],
    swiftLanguageModes: [.v5]
)
