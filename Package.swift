// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Sauger",
    platforms: [.iOS(.v17), .macOS(.v13)],
    targets: [
        .target(name: "DeviceShell"),
        .target(name: "SaugerCore", dependencies: [
            .target(name: "DeviceShell", condition: .when(platforms: [.iOS, .macOS]))
        ]),
        .testTarget(name: "SaugerTests", dependencies: ["SaugerCore"])
    ]
)
