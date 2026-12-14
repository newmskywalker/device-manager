// swift-tools-version:6.2
import PackageDescription

let uiSettings: [SwiftSetting] = [.defaultIsolation(MainActor.self)]

let package = Package(
    name: "DeviceManager",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "DeviceManager", targets: ["DeviceManager"]),
        .library(name: "DeviceManagerCore", targets: ["DeviceManagerCore"]),
        .executable(name: "dmctl", targets: ["dmctl"]),
    ],
    dependencies: [
        .package(url: "https://github.com/grpc/grpc-swift-2.git", from: "2.4.0"),
        .package(url: "https://github.com/grpc/grpc-swift-nio-transport.git", from: "2.13.0"),
        .package(url: "https://github.com/grpc/grpc-swift-protobuf.git", from: "2.5.0"),
        .package(url: "https://github.com/apple/swift-protobuf.git", from: "1.31.0"),
    ],
    targets: [
        // Platform-neutral domain model, capability protocols, plugin registry and stores.
        .target(name: "DeviceManagerCore"),

        // Code generated from the Android emulator's .proto files (Scripts/generate-protos.sh).
        .target(
            name: "EmulatorProtos",
            dependencies: [
                .product(name: "GRPCCore", package: "grpc-swift-2"),
                .product(name: "GRPCProtobuf", package: "grpc-swift-protobuf"),
                .product(name: "SwiftProtobuf", package: "swift-protobuf"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),

        // Android platform plugin: SDK discovery, adb host protocol, emulator gRPC control.
        .target(
            name: "PlatformAndroid",
            dependencies: [
                "DeviceManagerCore", "EmulatorProtos",
                .product(name: "GRPCCore", package: "grpc-swift-2"),
                .product(name: "GRPCNIOTransportHTTP2", package: "grpc-swift-nio-transport"),
            ]
        ),

        // iOS platform plugin: Xcode's iOS simulators via simctl and the simulator frameworks.
        .target(name: "PlatformIOS", dependencies: ["DeviceManagerCore"]),

        // In-memory platform used for previews, UI development and conformance tests.
        .target(name: "PlatformFake", dependencies: ["DeviceManagerCore"]),

        // SwiftUI/AppKit user interface, display rendering and input mapping.
        .target(name: "DeviceManagerUI", dependencies: ["DeviceManagerCore"], swiftSettings: uiSettings),

        // The app.
        .executableTarget(
            name: "DeviceManager",
            dependencies: ["DeviceManagerCore", "DeviceManagerUI", "PlatformAndroid", "PlatformIOS", "PlatformFake"],
            swiftSettings: uiSettings
        ),

        .executableTarget(name: "dmctl", dependencies: ["DeviceManagerCore", "PlatformAndroid", "PlatformIOS"]),
        .testTarget(name: "DeviceManagerCoreTests", dependencies: ["DeviceManagerCore", "PlatformFake"]),
        .testTarget(name: "PlatformIOSTests", dependencies: ["PlatformIOS", "DeviceManagerCore"]),
        .testTarget(name: "DeviceManagerUITests", dependencies: ["DeviceManagerUI", "DeviceManagerCore"], swiftSettings: uiSettings),
        .testTarget(name: "PlatformAndroidTests", dependencies: ["PlatformAndroid", "DeviceManagerCore", "EmulatorProtos"]),
    ]
)
