// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AGComputerUseDaemon",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(
            name: "AGComputerUseCore",
            targets: ["AGComputerUseCore"]
        ),
        .executable(
            name: "AGComputerUseDaemon",
            targets: ["AGComputerUseDaemon"]
        )
    ],
    targets: [
        .target(
            name: "AGComputerUseCore",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ImageIO"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        ),
        .executableTarget(
            name: "AGComputerUseDaemon",
            dependencies: ["AGComputerUseCore"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "AGComputerUseDaemonTests",
            dependencies: ["AGComputerUseCore"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
