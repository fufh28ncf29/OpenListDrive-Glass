// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "OpenListDrive",
    defaultLocalization: "zh-Hans",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "OpenListCore", targets: ["OpenListCore"]),
        .library(name: "OpenListSDK", targets: ["OpenListSDK"]),
        .library(name: "OpenListService", targets: ["OpenListService"]),
        .library(name: "OpenListSyncEngine", targets: ["OpenListSyncEngine"]),
        .library(name: "OpenListUpdate", targets: ["OpenListUpdate"]),
        .executable(name: "OpenListDrive", targets: ["OpenListDriveApp"])
    ],
    targets: [
        .target(
            name: "OpenListCore",
            dependencies: [],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        ),
        .target(
            name: "OpenListSDK",
            dependencies: ["OpenListCore"]
        ),
        .target(
            name: "OpenListService",
            dependencies: ["OpenListCore", "OpenListSDK"],
            linkerSettings: [
                .linkedFramework("Network")
            ]
        ),
        .target(
            name: "OpenListSyncEngine",
            dependencies: ["OpenListCore", "OpenListSDK"],
            linkerSettings: [
                .linkedFramework("CoreServices")
            ]
        ),
        .target(
            name: "OpenListUpdate",
            dependencies: ["OpenListCore"]
        ),
        .executableTarget(
            name: "OpenListDriveApp",
            dependencies: [
                "OpenListCore",
                "OpenListSDK",
                "OpenListService",
                "OpenListSyncEngine",
                "OpenListUpdate"
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("AVKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("QuickLookUI"),
                .linkedFramework("PDFKit"),
                .linkedFramework("WebKit")
            ]
        ),
        .testTarget(
            name: "OpenListCoreTests",
            dependencies: ["OpenListCore"]
        ),
        .testTarget(
            name: "OpenListSDKTests",
            dependencies: ["OpenListSDK", "OpenListService", "OpenListCore"]
        ),
        .testTarget(
            name: "OpenListSyncEngineTests",
            dependencies: ["OpenListSyncEngine", "OpenListSDK", "OpenListService", "OpenListCore"]
        )
    ]
)
