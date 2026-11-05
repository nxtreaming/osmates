// swift-tools-version: 6.0
// SF-12 probe P4: the filter's cost a frame.
import Foundation
import PackageDescription

let kit = ProcessInfo.processInfo.environment["OSMATES_KIT"] ?? "../../../../../Packages/OSMatesKit"
let package = Package(
    name: "bench",
    platforms: [.macOS("27.0")],
    dependencies: [.package(path: kit)],
    targets: [
        .executableTarget(
            name: "bench",
            dependencies: [
                .product(name: "OSMatesEgress", package: "OSMatesKit"),
                .product(name: "OSMatesDomain", package: "OSMatesKit"),
                .product(name: "OSMatesApplication", package: "OSMatesKit"),
            ])
    ]
)
