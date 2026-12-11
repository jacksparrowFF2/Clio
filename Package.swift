// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Clio",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "Clio", targets: ["ClioApp"]),
        .executable(name: "ClioTestRunner", targets: ["ClioTestRunner"]),
        .library(name: "ClipCore", targets: ["ClipCore"]),
        .library(name: "ClipStorage", targets: ["ClipStorage"]),
        .library(name: "ClipCapture", targets: ["ClipCapture"]),
        .library(name: "ClipEnrichment", targets: ["ClipEnrichment"]),
        .library(name: "ClipUI", targets: ["ClipUI"])
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0")
    ],
    targets: [
        .target(
            name: "ClipCore",
            dependencies: [],
            path: "Sources/ClipCore"
        ),
        .target(
            name: "ClipStorage",
            dependencies: [
                "ClipCore",
                .product(name: "GRDB", package: "GRDB.swift")
            ],
            path: "Sources/ClipStorage"
        ),
        .target(
            name: "ClipCapture",
            dependencies: [
                "ClipCore",
                "ClipStorage"
            ],
            path: "Sources/ClipCapture"
        ),
        .target(
            name: "ClipEnrichment",
            dependencies: [
                "ClipCore",
                "ClipStorage"
            ],
            path: "Sources/ClipEnrichment"
        ),
        .target(
            name: "ClipUI",
            dependencies: [
                "ClipCore",
                "ClipStorage",
                "ClipCapture",
                "ClipEnrichment"
            ],
            path: "Sources/ClipUI"
        ),
        .executableTarget(
            name: "ClioApp",
            dependencies: [
                "ClipCore",
                "ClipStorage",
                "ClipCapture",
                "ClipEnrichment",
                "ClipUI"
            ],
            path: "Sources/ClioApp"
        ),
        .executableTarget(
            name: "ClioTestRunner",
            dependencies: [
                "ClipCore",
                "ClipStorage",
                "ClipCapture",
                "ClipEnrichment",
                "ClipUI"
            ],
            path: "Sources/ClioTestRunner"
        ),
        .testTarget(
            name: "ClioTests",
            dependencies: [
                "ClipCore",
                "ClipStorage",
                "ClipCapture",
                "ClipEnrichment"
            ],
            path: "Tests/ClioTests"
        )
    ]
)
