// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "agy-computer-use",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "AgyCUCore", targets: ["AgyCUCore"]),
        .executable(name: "agy-cu", targets: ["agy-cu"]),
        .executable(name: "agy-cu-tests", targets: ["agy-cu-tests"]),
        .executable(name: "agy-cu-fixture", targets: ["agy-cu-fixture"]),
        .executable(name: "agy-cu-hid-probe", targets: ["agy-cu-hid-probe"])
    ],
    targets: [
        .target(
            name: "AgyCUCore",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CryptoKit"),
                .linkedFramework("ImageIO"),
                .linkedFramework("JavaScriptCore"),
                .linkedFramework("OSAKit"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("UniformTypeIdentifiers"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("Vision")
            ]
        ),
        .executableTarget(
            name: "agy-cu",
            dependencies: ["AgyCUCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "agy-cu-tests",
            dependencies: ["AgyCUCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "agy-cu-fixture",
            dependencies: [],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices")
            ]
        ),
        .executableTarget(
            name: "agy-cu-hid-probe",
            dependencies: [],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("Carbon")
            ]
        )
    ]
)
