// swift-tools-version: 6.0
import Foundation
import PackageDescription

let localArtifact = "Artifacts/llama.xcframework"
let packageDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let artifactDirectory = packageDirectory.appendingPathComponent(localArtifact)
let hasLocalArtifact = FileManager.default.fileExists(atPath: artifactDirectory.appendingPathComponent("Info.plist").path)
// The pinned archive has no tvOS slices. A metadata-only tvOS build is possible
// before the local framework is prepared.
let hasTVRuntime = hasLocalArtifact && ["tvos-arm64", "tvos-arm64_x86_64-simulator"].allSatisfy {
    FileManager.default.fileExists(atPath: artifactDirectory.appendingPathComponent("\($0)/llama.framework/llama").path)
}
let llamaPlatforms: [Platform] = hasTVRuntime ? [.iOS, .macOS, .tvOS] : [.iOS, .macOS]
let llama: Target = hasLocalArtifact
    ? .binaryTarget(name: "llama", path: localArtifact)
    : .binaryTarget(
        name: "llama",
        url: "https://github.com/ggml-org/llama.cpp/releases/download/b12939/llama-b12939-xcframework.zip",
        checksum: "1c4054d74c44ab9749efe86671a3b61c8cf15507ea21a3c57071fd97e8b106f5"
    )

let package = Package(
    name: "MediaflowAI",
    platforms: [.iOS(.v17), .macOS(.v14), .tvOS("26.0")],
    products: [.library(name: "MediaflowAI", targets: ["MediaflowAI"])],
    targets: [
        llama,
        .binaryTarget(
            name: "CLiteRTLM",
            url: "https://github.com/google-ai-edge/LiteRT-LM/releases/download/v0.20.0/CLiteRTLM.xcframework.zip",
            checksum: "ae6b2b2ea3e46964152110ad5bd64b754f39273add2eb4cc417bbbbd72c5e6e7"
        ),
        .binaryTarget(
            name: "CLiteRTLM_mac",
            url: "https://github.com/google-ai-edge/LiteRT-LM/releases/download/v0.20.0/CLiteRTLM_mac.xcframework.zip",
            checksum: "ed5943902177e8df2ec18c5a1e85b5dcb74b55e6cab84da95d0a00776fb4a270"
        ),
        .target(name: "MediaflowAI", dependencies: [
            .target(name: "llama", condition: .when(platforms: llamaPlatforms)),
            .target(name: "CLiteRTLM", condition: .when(platforms: [.iOS])),
            .target(name: "CLiteRTLM_mac", condition: .when(platforms: [.macOS]))
        ]),
        .executableTarget(name: "AssistantModelBenchmark", dependencies: ["MediaflowAI"]),
        .testTarget(name: "MediaflowAITests", dependencies: ["MediaflowAI"])
    ]
)
