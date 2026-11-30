// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "RambleTranscription",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "RambleTranscription", path: "Transcription"),
        .testTarget(name: "RambleTranscriptionTests", dependencies: ["RambleTranscription"], path: "Tests")
    ]
)
