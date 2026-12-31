// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Rita",
    defaultLocalization: "en",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "RitaProtocol", targets: ["RitaProtocol"]),
        .library(name: "RitaRuntime", targets: ["RitaRuntime"]),
        .executable(name: "rita-runtime", targets: ["RitaRuntimeCLI"]),
        .executable(name: "rita", targets: ["RitaCLI"]),
        .executable(name: "RitaApp", targets: ["RitaApp"])
    ],
    targets: [
        .target(
            name: "RitaProtocol",
            path: "runtime/Sources/RitaProtocol"
        ),
        .target(
            name: "RitaRuntime",
            dependencies: ["RitaProtocol"],
            path: "runtime/Sources/RitaRuntime",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("Security")
            ]
        ),
        .executableTarget(
            name: "RitaRuntimeCLI",
            dependencies: ["RitaProtocol", "RitaRuntime"],
            path: "runtime/Sources/RitaRuntimeCLI"
        ),
        .executableTarget(
            name: "RitaCLI",
            dependencies: ["RitaProtocol", "RitaRuntime"],
            path: "runtime/Sources/RitaCLI"
        ),
        .executableTarget(
            name: "RitaApp",
            dependencies: ["RitaProtocol", "RitaRuntime"],
            path: "app/Sources/RitaApp",
            resources: [
                .process("Resources"), .copy("Office")
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("WebKit")
            ]
        ),
        .testTarget(
            name: "RitaAppTests",
            dependencies: ["RitaApp", "RitaProtocol", "RitaRuntime"],
            path: "app/Tests/RitaAppTests"
        ),
        .testTarget(
            name: "RitaRuntimeTests",
            dependencies: ["RitaProtocol", "RitaRuntime"],
            path: "runtime/Tests/RitaRuntimeTests"
        )
    ]
)
