// swift-tools-version:5.9
import PackageDescription

/// Coordinates, datum conversion and route geometry. It knows nothing about sessions, storage or UI.
let package = Package(
    name: "GeoKit",
    platforms: [.iOS(.v16)],
    products: [.library(name: "GeoKit", targets: ["GeoKit"])],
    targets: [.target(name: "GeoKit")]
)
