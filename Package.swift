// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "ContribBar",
    platforms: [.macOS("26.0")],
    targets: [
        .executableTarget(name: "ContribBar", path: "Sources/ContribBar"),
        // Pure logic only (PR rollups, sorting, filters, availability); `@testable import` of the executable target.
        .testTarget(name: "ContribBarTests", dependencies: ["ContribBar"], path: "Tests/ContribBarTests"),
    ]
)
