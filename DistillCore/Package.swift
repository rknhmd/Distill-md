// swift-tools-version:6.0
//
// DistillCore: the conversion engine, shared by the app, the `distill`
// CLI, and the MCP server. Owns the two approved package dependencies
// (ZIPFoundation, CoreXLSX); everything else is Apple frameworks.
//
import PackageDescription

let package = Package(
    name: "DistillCore",
    platforms: [
        // Same minimum as the app and the `distill` CLI. Vision's
        // RecognizeDocumentsRequest (tables on OCR'd pages) needs macOS 26.
        .macOS("26.5"),
    ],
    products: [
        .library(name: "DistillCore", targets: ["DistillCore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/weichsel/ZIPFoundation.git", from: "0.9.16"),
        .package(url: "https://github.com/CoreOffice/CoreXLSX.git", from: "0.14.1"),
    ],
    targets: [
        .target(
            name: "DistillCore",
            dependencies: ["ZIPFoundation", "CoreXLSX"]
        ),
    ]
)
