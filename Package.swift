// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "finderchen",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "FinderchenKit", targets: ["FinderchenKit"]),
        .library(name: "FinderchenUI", targets: ["FinderchenUI"]),
    ],
    targets: [
        .target(name: "FinderchenKit"),
        .target(name: "FinderchenUI", dependencies: ["FinderchenKit"]),
        // Measures the speed targets in a real window; not part of the app. Run by scripts/measure.sh.
        .executableTarget(name: "finderchen-bench", dependencies: ["FinderchenKit", "FinderchenUI"]),
        .testTarget(name: "FinderchenBenchTests", dependencies: ["finderchen-bench"]),
        .testTarget(name: "FinderchenKitTests", dependencies: ["FinderchenKit"]),
        .testTarget(name: "FinderchenUITests", dependencies: ["FinderchenUI"]),
    ]
)
