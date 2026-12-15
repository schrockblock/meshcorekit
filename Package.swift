// swift-tools-version: 6.3

import PackageDescription

let package = Package(
    name: "MeshCoreKit",
    platforms: [.iOS(.v17), .macOS(.v13), .macCatalyst(.v17)],
    products: [
        .library(name: "MeshCoreKit", targets: ["MeshCoreKit"]),
        .library(name: "MeshCoreMock", targets: ["MeshCoreMock"]),
    ],
    dependencies: [
        .package(url: "https://github.com/schrockblock/fcb.git", branch: "main"),
        .package(url: "https://github.com/NordicSemiconductor/IOS-CoreBluetooth-Mock.git", from: "1.0.0"),
        // Test-only (ImmediateClock, TestClock, LockIsolated). Already in the graph via FCB.
        .package(url: "https://github.com/pointfreeco/swift-composable-architecture", from: "1.0.0"),
    ],
    targets: [
        .target(
            name: "MeshCoreKit",
            dependencies: [
                .product(name: "FCBComposable", package: "FCB"),
            ]
        ),
        .target(
            name: "MeshCoreMock",
            dependencies: [
                "MeshCoreKit",
                .product(name: "CoreBluetoothMock", package: "IOS-CoreBluetooth-Mock"),
            ]
        ),
        .testTarget(
            name: "MeshCoreKitTests",
            dependencies: [
                "MeshCoreKit",
                "MeshCoreMock",
                .product(name: "FCBComposable", package: "FCB"),
                .product(name: "CoreBluetoothMock", package: "IOS-CoreBluetooth-Mock"),
                .product(name: "ComposableArchitecture", package: "swift-composable-architecture"),
            ],
            exclude: ["Fixtures"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
