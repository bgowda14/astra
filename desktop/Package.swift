// swift-tools-version: 6.0
import PackageDescription

// Astra for the Mac: a menu-bar app with hold-to-talk (⌥Space) and a Command
// Center window. Build the app with ./build.sh (it wraps this into Astra.app).
let package = Package(
    name: "AstraDesktop",
    platforms: [.macOS("26.0")],
    targets: [
        .executableTarget(
            name: "AstraDesktop",
            path: "Sources/AstraDesktop",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
