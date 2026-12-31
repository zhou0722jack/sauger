// swift-tools-version: 5.10
import PackageDescription
import Foundation

// Optional Linux-hosted integration tests link the same interpreter as xtool.
// A normal SwiftPM build remains offline and has no iSH dependency.
#if os(Linux)
let ishRoot = ProcessInfo.processInfo.environment["SAUGER_ISH_TEST_ROOT"]
#else
let ishRoot: String? = nil
#endif
let ishFlags: [SwiftSetting] = ishRoot == nil ? [] : [.define("SAUGER_ISH")]

let package = Package(
    name: "Sauger",
    platforms: [.iOS(.v17), .macOS(.v13)],
    targets: [
        .target(name: "DeviceShell", cSettings: ishRoot == nil ? [] : [.define("SAUGER_ISH")]),
        .target(name: "SaugerCore", dependencies: [
            .target(name: "DeviceShell", condition: .when(platforms: ishRoot == nil ? [.iOS, .macOS] : [.linux, .iOS, .macOS]))
        ], swiftSettings: ishFlags, linkerSettings: ishRoot.map {
            // Swift Build loads XCTest suites as DSOs. iSH's x86_64 assembler
            // passes state in r11, which a PLT trampoline would overwrite.
            [.unsafeFlags(["-Xlinker", "-Bsymbolic", "-Xlinker", $0 + "/ish.a",
                           "-Xlinker", "-l:libsqlite3.so.0"]), .linkedLibrary("z")]
        } ?? []),
        .testTarget(name: "SaugerTests", dependencies: ["SaugerCore"], swiftSettings: ishFlags)
    ]
)
