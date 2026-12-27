// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AndroidNetworkTest",
    platforms: [.macOS(.v14)],
    dependencies: [.package(path: "../../../Packages/VolyCore")],
    targets: [
        .testTarget(
            name: "AndroidNetworkTests",
            dependencies: [
                .product(name: "VolyCore", package: "VolyCore"),
                .product(name: "VolyHost", package: "VolyCore"),
            ],
            path: "Tests"
        )
    ]
)
