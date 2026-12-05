// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "HealthPaneRelay",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "healthpane-relay", targets: ["healthpane-relay"]),
    ],
    dependencies: [
        .package(path: "../HealthPaneKit"),
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", from: "2.0.0"),
        // SQLite built from source, so the server needs no system libraries.
        .package(url: "https://github.com/vapor/sqlite-nio.git", from: "1.10.0"),
        // HTTP/2 for Apple's push service, which speaks nothing else.
        .package(url: "https://github.com/swift-server/async-http-client.git", from: "1.21.0"),
        // Signs the push service's tokens on Linux. Apple platforms use CryptoKit itself.
        .package(url: "https://github.com/apple/swift-crypto.git", "4.3.1" ..< "6.0.0"),
    ],
    targets: [
        .target(
            name: "HealthPaneRelay",
            dependencies: [
                .product(name: "HealthPaneSecurity", package: "HealthPaneKit"),
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "SQLiteNIO", package: "sqlite-nio"),
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
            ]
        ),
        .executableTarget(name: "healthpane-relay", dependencies: ["HealthPaneRelay"]),
        .testTarget(
            name: "HealthPaneRelayTests",
            dependencies: [
                "HealthPaneRelay",
                .product(name: "HealthPaneSync", package: "HealthPaneKit"),
                .product(name: "HummingbirdTesting", package: "hummingbird"),
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
            ]
        ),
    ]
)
