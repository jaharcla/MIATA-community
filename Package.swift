// swift-tools-version:5.9
import Foundation
import PackageDescription

let isIOSBuild = ProcessInfo.processInfo.environment["MIATA_IOS_BUILD"] == "1"
let products: [Product] = isIOSBuild
    ? [.library(name: "MiataApp", targets: ["MiataApp"]), .library(name: "MiataCore", targets: ["MiataCore"])]
    : [.library(name: "MiataCore", targets: ["MiataCore"])]
var targets: [Target] = [
    .target(name: "MiataProvider", path: "Sources/MiataProvider"),
    .systemLibrary(name: "CZlib", path: "Sources/MiataCore/CZlib"),
    .systemLibrary(name: "CSQLite", path: "Sources/CSQLite", pkgConfig: "sqlite3", providers: [.apt(["libsqlite3-dev"])]),
    .target(name: "MiataCore", dependencies: [
        .product(name: "FlyingFox", package: "FlyingFox"), .product(name: "FlyingSocks", package: "FlyingFox"), "MiataProvider",
        .product(name: "_CryptoExtras", package: "swift-crypto"),
        .product(name: "Crypto", package: "swift-crypto"), "CZlib", "CSQLite"
    ], path: "Sources/MiataCore")
]
if isIOSBuild {
    targets.append(.target(name: "MiataApp", dependencies: ["MiataCore", .product(name: "FlyingSocks", package: "FlyingFox")], path: "MiataApp"))
} else {
    targets.append(.testTarget(name: "MiataProviderTests", dependencies: ["MiataProvider", "MiataCore"], path: "Tests/MiataProviderTests"))
    targets.append(.testTarget(name: "MiataCoreTests", dependencies: [
        "MiataCore", .product(name: "_CryptoExtras", package: "swift-crypto"),
        .product(name: "Crypto", package: "swift-crypto"), "CZlib", "CSQLite"
    ], path: "Tests/MiataCoreTests"))
}

let package = Package(
    name: "Miata",
    platforms: [.iOS(.v15)],
    products: products,
    dependencies: [
        .package(url: "https://github.com/swhitty/FlyingFox.git", from: "0.14.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.0.0")
    ],
    targets: targets
)
