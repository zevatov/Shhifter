// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "LiquidMixer",
    platforms: [
        .macOS("26.0")
    ],
    products: [
        .executable(name: "LiquidMixer", targets: ["LiquidMixer"])
    ],
    targets: [
        .executableTarget(
            name: "LiquidMixer",
            path: "Sources/LiquidMixer",
            linkerSettings: [
                .linkedFramework("Accelerate"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Carbon"),
                .linkedFramework("ServiceManagement")
            ]
        )
    ]
)
