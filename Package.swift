// swift-tools-version: 5.9
import PackageDescription

// The same core (Foundation + AVFoundation) is compiled into the macOS app by Xcode.
let package = Package(
    name: "RezkaloadCore",
    platforms: [.macOS(.v14)],
    products: [.library(name: "RezkaloadCore", targets: ["RezkaloadCore"])],
    targets: [
        .target(name: "RezkaloadCore", path: "Rezkaload/Core"),
        .testTarget(name: "RezkaloadCoreTests", dependencies: ["RezkaloadCore"],
                    path: "Tests/RezkaloadCoreTests", resources: [.copy("Fixtures")])
    ]
)
