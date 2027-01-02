import Foundation
import PackagePlugin

/// SwiftPM resources belong inside the package. Copy the canonical Cockpit prompt writing
/// skill files from the repository into the build products, with each source declared as an
/// input for incremental builds.
@main
struct BundleH3PromptSkill: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        let skillRoot = context.package.directoryURL
            .deletingLastPathComponent()
            .appending(path: "pod/render/custom_nodes/ComfyUI-MMH3-ClipLoops/skills")
        let files: [(source: String, output: String)] = [
            ("h3-prompt-writing/SKILL.md", "h3-prompt-writing-SKILL.md"),
            ("h3-prompt-writing/references/base-en.txt", "h3-prompt-writing-base-en.txt"),
            ("h3-prompt-writing/references/ref-en.txt", "h3-prompt-writing-ref-en.txt"),
            ("h3-prompt-writing/references/pipe-timeline-en.txt", "h3-prompt-writing-pipe-timeline-en.txt"),
            ("h3-image-prompt-writing/references/t2i-en.txt", "h3-image-prompt-writing-t2i-en.txt"),
            ("h3-image-prompt-writing/references/edit-en.txt", "h3-image-prompt-writing-edit-en.txt"),
        ]
        return files.map { entry in
            let source = skillRoot.appending(path: entry.source)
            let output = context.pluginWorkDirectoryURL.appending(path: entry.output)
            return .buildCommand(
                displayName: "Bundle \(entry.source)",
                executable: URL(filePath: "/bin/cp"),
                arguments: [source.path, output.path],
                inputFiles: [source],
                outputFiles: [output]
            )
        }
    }
}
