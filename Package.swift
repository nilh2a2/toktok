// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TokTok",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "TokTokCore", targets: ["TokTokCore"]),
        .executable(name: "TokTok", targets: ["TokTok"])
    ],
    targets: [
        .target(
            name: "TokTokCore",
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        .executableTarget(
            name: "TokTok",
            dependencies: ["TokTokCore"]
        ),
        .testTarget(
            name: "TokTokCoreTests",
            dependencies: ["TokTokCore"]
        )
    ]
)
