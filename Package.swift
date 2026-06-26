// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "cmdcmd",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0"),
    ],
    targets: [
        .target(
            name: "CMultitouch",
            linkerSettings: [
                .linkedFramework("CoreFoundation"),
            ]
        ),
        .executableTarget(
            name: "cmdcmd",
            dependencies: [
                "CMultitouch",
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreFoundation"),
            ]
        ),
    ]
)
