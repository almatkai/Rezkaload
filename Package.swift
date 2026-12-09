// swift-tools-version: 5.9
import PackageDescription

// The same core (Foundation + AVFoundation) is compiled into the macOS app by Xcode.
let package = Package(
    name: "RezkaloadCore",
    platforms: [.macOS(.v14)],
    products: [.library(name: "RezkaloadCore", targets: ["RezkaloadCore"]),
               .executable(name: "watch-host-cli", targets: ["WatchHostCLI"])],
    targets: [
        .target(name: "RezkaloadCore", path: "Rezkaload/Core"),
        .executableTarget(name: "WatchHostCLI", dependencies: ["RezkaloadCore"], path: "scripts/watch-host-cli"),
        .testTarget(name: "RezkaloadCoreTests", dependencies: ["RezkaloadCore"],
                    path: "Tests/RezkaloadCoreTests", resources: [.copy("Fixtures")])
    ]
)
