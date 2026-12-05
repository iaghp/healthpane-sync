// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "HealthPaneKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "HealthPaneSync", targets: ["HealthPaneSync"]),
        .library(name: "HealthPaneSecurity", targets: ["HealthPaneSecurity"]),
        .library(name: "HealthPaneStore", targets: ["HealthPaneStore"]),
    ],
    dependencies: [
        // Apple's open-source CryptoKit for Linux (the relay and CI). Apple platforms use CryptoKit itself.
        .package(url: "https://github.com/apple/swift-crypto.git", "4.3.1" ..< "6.0.0"),
    ],
    targets: [
        .target(name: "HealthPaneSync", dependencies: ["HealthPaneSecurity"]),
        .target(
            name: "HealthPaneSecurity",
            dependencies: [
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
            ]
        ),
        .target(
            name: "HealthPaneStore",
            dependencies: [
                "HealthPaneSync",
                .target(name: "CSQLite", condition: .when(platforms: [.linux])),
            ]
        ),
        // The system SQLite on Linux (`apt install libsqlite3-dev`). Apple platforms ship it as SQLite3.
        .systemLibrary(name: "CSQLite", providers: [.apt(["libsqlite3-dev"])]),
        .testTarget(name: "HealthPaneSyncTests", dependencies: ["HealthPaneSync", "HealthPaneSecurity"]),
        .testTarget(name: "HealthPaneSecurityTests", dependencies: ["HealthPaneSecurity"]),
        .testTarget(name: "HealthPaneStoreTests", dependencies: ["HealthPaneStore", "HealthPaneSync", "HealthPaneSecurity"]),
    ]
)
