// swift-tools-version: 6.2
import PackageDescription

// What uses WebRTC in the remote screen (planes/pantalla-remota.md): the peer, the viewer and its
// video surface, and the Mac host's session. Kept out of HappierKit, which the widgets, keyboard
// and watch also link (WebRTC has no watchOS build). Run ./fetch-webrtc.sh first (XcodeGen runs it).
let package = Package(
    name: "HappierScreenKit",
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [
        .library(name: "HappierScreenKit", targets: ["HappierScreenKit"]),
    ],
    dependencies: [
        .package(path: "../HappierKit"),
    ],
    targets: [
        // stasel/WebRTC 158.0.0, checksum-verified by fetch-webrtc.sh.
        .binaryTarget(name: "WebRTC", path: "Vendor/WebRTC.xcframework"),
        .target(
            name: "HappierScreenKit",
            dependencies: ["WebRTC", .product(name: "HappierKit", package: "HappierKit")]
        ),
        .testTarget(
            name: "HappierScreenKitTests",
            dependencies: ["HappierScreenKit"]
        ),
    ]
)
