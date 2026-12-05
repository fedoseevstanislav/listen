// swift-tools-version: 6.2

import Foundation
import PackageDescription

let localFluidAudio = ProcessInfo.processInfo.environment["LISTEN_FLUIDAUDIO_PATH"]
let fluidAudio: Package.Dependency
let fluidAudioIdentity: String
if let path = localFluidAudio, !path.isEmpty {
    fluidAudio = .package(path: path, traits: ["Diarizer"])
    fluidAudioIdentity = URL(fileURLWithPath: path).lastPathComponent
} else {
    fluidAudio = .package(
        url: "https://github.com/FluidInference/FluidAudio.git",
        branch: "main",
        traits: ["Diarizer"]
    )
    fluidAudioIdentity = "FluidAudio"
}

let cliInfoPlist = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("Sources/ListenCLI/Info.plist").path

let package = Package(
    name: "Listen",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "ListenCore", targets: ["ListenCore"]),
        .library(name: "ListenLocalANE", targets: ["ListenLocalANE"]),
        .executable(name: "ListenCLI", targets: ["ListenCLI"]),
    ],
    dependencies: [fluidAudio],
    targets: [
        .target(name: "ListenCore"),
        .target(name: "ListenLocalANE", dependencies: [
            "ListenCore",
            .product(name: "FluidAudio", package: fluidAudioIdentity),
        ]),
        .executableTarget(
            name: "ListenCLI",
            dependencies: ["ListenCore", "ListenLocalANE"],
            exclude: ["Info.plist"],
            linkerSettings: [.unsafeFlags([
                "-Xlinker", "-sectcreate", "-Xlinker", "__TEXT",
                "-Xlinker", "__info_plist", "-Xlinker", cliInfoPlist,
            ], .when(platforms: [.macOS]))]
        ),
        .testTarget(name: "ListenCoreTests", dependencies: ["ListenCore"]),
    ]
)
