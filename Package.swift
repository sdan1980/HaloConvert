// swift-tools-version:5.3
import PackageDescription

let package = Package(
    name: "HaloConvert",
    platforms: [
        .macOS(.v11)
    ],
    products: [
        .executable(name: "HaloConvert", targets: ["HaloConvertApp"]),
        .library(name: "HaloCore", targets: ["HaloCore"]),
        .library(name: "HaloConverters", targets: ["HaloConverters"]),
        .library(name: "HaloEventMonitor", targets: ["HaloEventMonitor"]),
        .library(name: "HaloRadialUI", targets: ["HaloRadialUI"])
    ],
    targets: [
        .target(
            name: "HaloCore",
            dependencies: []
        ),
        .target(
            name: "HaloConverters",
            dependencies: ["HaloCore"]
        ),
        .target(
            name: "HaloEventMonitor",
            dependencies: ["HaloCore"]
        ),
        .target(
            name: "HaloRadialUI",
            dependencies: ["HaloCore"]
        ),
        .target(
            name: "HaloConvertApp",
            dependencies: [
                "HaloCore",
                "HaloConverters",
                "HaloEventMonitor",
                "HaloRadialUI"
            ]
        ),
        .testTarget(
            name: "HaloConvertTests",
            dependencies: [
                "HaloCore",
                "HaloConverters",
                "HaloEventMonitor",
                "HaloRadialUI"
            ]
        )
    ]
)
