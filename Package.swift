// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "CoreDataPublisher",
    platforms: [
        .macOS(.v12),
        .iOS(.v15),
        .tvOS(.v15),
        .watchOS(.v8),
    ],
    products: [
        .library(
            name: "CoreDataPublisher",
            targets: ["CoreDataPublisher"]
        ),
    ],
    targets: [
        .target(
            name: "CoreDataPublisher"
        ),
        .testTarget(
            name: "CoreDataPublisherTests",
            dependencies: ["CoreDataPublisher"],
            resources: [
                .process("Resources"),
            ]
        ),
    ]
)
