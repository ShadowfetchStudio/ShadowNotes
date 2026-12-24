// swift-tools-version: 5.10
// ShadowNotes — libraries, agent bridge helper and tests.
// The macOS app bundle itself is produced from project.yml (XcodeGen); see Docs/BUILDING.md.
import PackageDescription

let package = Package(
    name: "ShadowNotes",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "ShadowNotesCore", targets: ["ShadowNotesCore"]),
        .library(name: "ShadowNotesStorage", targets: ["ShadowNotesStorage"]),
        .library(name: "ShadowNotesMedia", targets: ["ShadowNotesMedia"]),
        .library(name: "ShadowNotesAgentProtocol", targets: ["ShadowNotesAgentProtocol"]),
        .library(name: "ShadowNotesAgentService", targets: ["ShadowNotesAgentService"]),
        .library(name: "ShadowNotesUI", targets: ["ShadowNotesUI"]),
        .executable(name: "shadownotes-agent", targets: ["shadownotes-agent"]),
    ],
    targets: [
        .target(name: "ShadowNotesCore"),
        .target(
            name: "ShadowNotesStorage",
            dependencies: ["ShadowNotesCore"],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .target(name: "ShadowNotesMedia", dependencies: ["ShadowNotesCore", "ShadowNotesStorage"]),
        .target(name: "ShadowNotesAgentProtocol"),
        .target(
            name: "ShadowNotesAgentService",
            dependencies: ["ShadowNotesCore", "ShadowNotesStorage", "ShadowNotesAgentProtocol"]
        ),
        .target(
            name: "ShadowNotesUI",
            dependencies: [
                "ShadowNotesCore", "ShadowNotesStorage", "ShadowNotesMedia",
                "ShadowNotesAgentProtocol", "ShadowNotesAgentService",
            ]
        ),
        .executableTarget(name: "shadownotes-agent", dependencies: ["ShadowNotesAgentProtocol"]),
        // Development/test host: runs the agent bridge without the GUI. Not shipped in the app bundle.
        .executableTarget(name: "shadownotes-devhost", dependencies: ["ShadowNotesCore", "ShadowNotesStorage", "ShadowNotesAgentService"]),
        // Development tool: builds synthetic demo and benchmark workspaces and prints measured timings. Not shipped.
        .executableTarget(name: "shadownotes-fixtures", dependencies: ["ShadowNotesCore", "ShadowNotesStorage"]),
        .testTarget(name: "CoreTests", dependencies: ["ShadowNotesCore"]),
        .testTarget(name: "StorageTests", dependencies: ["ShadowNotesCore", "ShadowNotesStorage", "ShadowNotesMedia"]),
        .testTarget(
            name: "AgentTests",
            dependencies: [
                "ShadowNotesCore", "ShadowNotesStorage", "ShadowNotesAgentProtocol",
                "ShadowNotesAgentService", "shadownotes-agent", "shadownotes-devhost",
            ]
        ),
        .testTarget(name: "EditorTests", dependencies: ["ShadowNotesCore", "ShadowNotesStorage", "ShadowNotesUI"]),
    ]
)
