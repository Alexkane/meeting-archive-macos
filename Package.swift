// swift-tools-version: 6.0
import PackageDescription

// A SwiftPM package rather than an .xcodeproj: it builds from the command line
// and in CI with no generated project file to drift, and Xcode opens
// Package.swift directly. scripts/build-app.sh assembles the .app bundle.
let package = Package(
    name: "MeetingArchive",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "ArchiveCore", targets: ["ArchiveCore"]),
        .executable(name: "meeting-archive-mcp", targets: ["MCPServer"]),
        .executable(name: "MeetingArchive", targets: ["MeetingArchive"]),
        .executable(name: "license-tool", targets: ["LicenseTool"]),
    ],
    targets: [
        // No third-party dependencies (MACOS_APP.md §2.3): system SQLite only.
        .target(name: "ArchiveCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        // The helper carries its own Info.plist inside the binary: see the
        // comment in Resources/Helper-Info.plist for why the sandbox needs it.
        .executableTarget(
            name: "MCPServer", dependencies: ["ArchiveCore"],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist",
                                           "-Xlinker", Context.packageDirectory + "/Resources/Helper-Info.plist"])]
        ),
        .executableTarget(name: "MeetingArchive", dependencies: ["ArchiveCore"]),
        // For the seller: makes signing keys and issues licence keys. Never bundled.
        .executableTarget(name: "LicenseTool", dependencies: ["ArchiveCore"]),
        .testTarget(name: "ArchiveCoreTests", dependencies: ["ArchiveCore"]),
        .testTarget(
            name: "ConformanceTests",
            // Depending on MCPServer makes `swift test` build the helper the
            // conformance suite launches as a subprocess.
            dependencies: ["ArchiveCore", "MCPServer"],
            exclude: ["Sessions", "Drivers"]
        ),
    ]
)
