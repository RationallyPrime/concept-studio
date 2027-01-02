// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "ConceptStudio",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "ConceptCore", targets: ["ConceptCore"]),
        .executable(name: "ConceptStudio", targets: ["ConceptStudio"]),
        .executable(name: "shots-export", targets: ["ShotsExportTool"]),
    ],
    traits: [.trait(name: "SparkleUpdates", description: "Developer ID in-app updates")],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle.git", exact: "2.10.1"),
        .package(url: "https://github.com/jpsim/Yams.git", from: "6.0.2"),
        // Mirror of Microsoft's 1.24.2 bindings and checksum-verified release archives.
        .package(
            url: "https://github.com/tryAGI/onnxruntime-swift-package-manager.git",
            revision: "39ec45a96a53b3cacbef38a6fbf0fb27fa6d5369"
        ),
        .package(path: "PrevisCore"),
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", from: "1.0.0"),
    ],
    targets: [
        .target(
            name: "ConceptCore",
            dependencies: [.product(name: "Yams", package: "Yams")],
            resources: [
                .copy("Resources/Skills"), .copy("Resources/ModelList.json"),
                .copy("Resources/JobInstructions"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "ShotsMedia",
            dependencies: [.product(name: "PrevisCore", package: "PrevisCore"), "ConceptCore"],
            resources: [.copy("Resources"), .copy("../ConceptStudio/Resources/Training/model-table.json")],
            swiftSettings: [.swiftLanguageMode(.v6)],
            plugins: ["BundleH3PromptSkill"]
        ),
        .executableTarget(
            name: "ShotsExportTool",
            dependencies: ["ShotsMedia"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .executableTarget(
            name: "ConceptStudio",
            dependencies: [
                .product(name: "Sparkle", package: "Sparkle", condition: .when(traits: ["SparkleUpdates"])),
                "ConceptCore", .product(name: "Yams", package: "Yams"),
                .product(name: "onnxruntime", package: "onnxruntime-swift-package-manager"),
                .product(name: "PrevisCore", package: "PrevisCore"), "ShotsMedia",
                .product(name: "MCP", package: "swift-sdk"),
            ],
            resources: [
                .copy("Resources/Demo"), .process("Resources/PictureGuides"), .process("Resources/OpenAI"),
                .copy("Resources/Training"),
                .copy("Resources/compute_policy.py"), .copy("Resources/Version.txt"),
                .copy("Resources/Glossary"), .copy("Resources/Fonts"), .copy("Resources/Cockpit"),
                .copy("Resources/ShotPromptWriter.md"),
                // The manual that ships in the app, which Help answers from.
                .copy("../../docs/manual/Manual.md"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)],
            linkerSettings: [.linkedFramework("AVKit")],
            plugins: ["BundleBetaDocuments"]
        ),
        .plugin(name: "BundleBetaDocuments", capability: .buildTool()),
        .plugin(name: "BundleH3PromptSkill", capability: .buildTool()),
        .testTarget(
            name: "ConceptCoreTests",
            dependencies: ["ConceptCore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "ConceptStudioTests",
            dependencies: ["ConceptStudio", .product(name: "MCP", package: "swift-sdk")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "ShotsMediaTests",
            dependencies: ["ShotsMedia", .product(name: "PrevisCore", package: "PrevisCore")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
