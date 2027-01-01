// swift-tools-version: 5.10
import PackageDescription
import Foundation

// Optional Linux-hosted integration tests link the same interpreter as xtool.
// A normal SwiftPM build remains offline and has no LinuxRunner dependency.
#if os(Linux)
let linuxRoot = ProcessInfo.processInfo.environment["SAUGER_ARM64_TEST_ROOT"]
#else
let linuxRoot: String? = nil
#endif
let linuxFlags: [SwiftSetting] = linuxRoot == nil ? [] : [.define("SAUGER_ARM64")]

let package = Package(
    name: "Sauger",
    platforms: [.iOS(.v17), .macOS(.v13)],
    targets: [
        .target(name: "DeviceShell", cSettings: linuxRoot == nil ? [] : [.define("SAUGER_ARM64")]),
        .target(name: "SaugerCore", dependencies: [
            .target(name: "DeviceShell", condition: .when(platforms: linuxRoot == nil ? [.iOS, .macOS] : [.linux, .iOS, .macOS]))
        ], swiftSettings: linuxFlags, linkerSettings: linuxRoot.map {
            [.unsafeFlags(["-Xlinker", $0 + "/runner.a", "-Xlinker", "-l:libsqlite3.so.0"]),
             .linkedLibrary("z"), .linkedLibrary("m")]
        } ?? []),
        .testTarget(name: "SaugerTests", dependencies: ["SaugerCore"], swiftSettings: linuxFlags)
    ]
)
