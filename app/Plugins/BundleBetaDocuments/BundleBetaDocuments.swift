import Foundation
import PackagePlugin

/// SwiftPM resources belong inside the package. Copy the canonical files from the repository
/// into the build products, with each source declared as an input for incremental builds.
@main
struct BundleBetaDocuments: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        let root = context.package.directoryURL.deletingLastPathComponent()
        let files = [
            "TERMS.md",
            "PRIVACY.md",
            "LICENSE",
            "THIRD-PARTY-LICENSES.md",
            "pod/images/render/weights.txt",
            "pod/images/render/fetch-weights.sh",
        ]
        return files.map { name in
            let source = root.appending(path: name)
            let output = context.pluginWorkDirectoryURL.appending(path: source.lastPathComponent)
            return .buildCommand(
                displayName: "Bundle \(name)", executable: URL(filePath: "/bin/cp"),
                arguments: [source.path, output.path], inputFiles: [source], outputFiles: [output]
            )
        }
    }
}
