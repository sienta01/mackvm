// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "MacKVM",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "MacKVM", targets: ["MacKVM"]),
    ],
    targets: [
        // Objective-C bridge to the private CGVirtualDisplay API (resolved at runtime).
        .target(
            name: "CVirtualDisplay",
            path: "Sources/CVirtualDisplay",
            cSettings: [.unsafeFlags(["-fobjc-arc"])],
            linkerSettings: [.linkedFramework("CoreGraphics"), .linkedFramework("Foundation")]
        ),
        .executableTarget(
            name: "MacKVM",
            dependencies: ["CVirtualDisplay"],
            path: "Sources/MacKVM",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("IOKit"),
                .linkedFramework("SystemConfiguration"),
                .linkedFramework("ServiceManagement"),
                // An empty __CGPreLoginApp section. Before login, macOS accepts keys and clicks
                // only from programs that have it (Apple's own screen sharing agent does too).
                .unsafeFlags(["-sectcreate", "__CGPreLoginApp", "__cgpreloginapp", "/dev/null"]
                    .flatMap { ["-Xlinker", $0] }),
            ]
        ),
        .testTarget(
            name: "MacKVMTests",
            dependencies: ["MacKVM"],
            path: "Tests/MacKVMTests"
        ),
    ]
)
