// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "XMRadioCore",
    platforms: [.macOS(.v12), .iOS(.v15), .watchOS(.v10)],
    products: [.library(name: "RadioQuality", targets: ["RadioQuality"]), .library(name: "XMRadioCore", targets: ["XMRadioCore"])],
    targets: [
        .target(name: "RadioQuality"),
        .target(name: "XMRadioCore", dependencies: ["RadioQuality"]),
        .testTarget(name: "XMRadioCoreTests", dependencies: ["XMRadioCore"])
    ]
)
