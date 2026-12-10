// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "AgentSwitch",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "AgentSwitchCore",
            targets: ["AgentSwitchCore"]
        ),
        .executable(
            name: "AgentSwitchApp",
            targets: ["AgentSwitchApp"]
        )
    ],
    targets: [
        .target(
            name: "AgentSwitchCore",
            path: "Sources/AgentSwitchCore"
        ),
        .executableTarget(
            name: "AgentSwitchApp",
            dependencies: ["AgentSwitchCore"],
            path: "Sources/AgentSwitchApp"
        ),
        .testTarget(
            name: "AgentSwitchCoreTests",
            dependencies: ["AgentSwitchCore"],
            path: "Tests/AgentSwitchCoreTests"
        )
    ]
)
