// swift-tools-version: 6.2
import Foundation
import PackageDescription

// The official app's private package goes in Pro, a checkout only the official build has; without it the app builds
// from source with no account (ADR-0164). Xcode's manifest sandbox reads only inside this folder, and its manifest
// cache keys this file by its text, so `make edition` builds with Pro in derived data of its own.
let official = FileManager.default.fileExists(atPath: Context.packageDirectory + "/Pro/Package.swift")

let package = Package(
    name: "OSMatesEdition",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "OSMatesEdition", targets: ["OSMatesEdition"])
    ],
    dependencies: [.package(path: "../OSMatesKit")] + (official ? [.package(path: "Pro")] : []),
    targets: [
        .target(
            name: "OSMatesEdition",
            dependencies: [
                .product(name: "OSMatesApplication", package: "OSMatesKit"),
                .product(name: "OSMatesDomain", package: "OSMatesKit"),
            ] + (official ? [.product(name: "OSMatesPro", package: "Pro")] : []),
            swiftSettings: official ? [.define("OSMATES_OFFICIAL_EDITION")] : [])
    ]
)
