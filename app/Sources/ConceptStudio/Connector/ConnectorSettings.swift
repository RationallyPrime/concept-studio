import AppKit
import SwiftUI

/// Adds the connector to Claude, or gives the two values another AI app asks for.
struct ConnectorSettings: View {
    @State private var note: String?

    private static let claude = "com.anthropic.claudefordesktop"

    var body: some View {
        StudioSection(
            title: "Connect an AI app",
            subtitle: "Let Claude, ChatGPT or another app on this Mac read and rewrite your films and captions, choose "
                + "takes, trim the cut and export. It can start paid work only within an amount you approve here for "
                + "one task."
        ) {
            VStack(alignment: .leading, spacing: 10) {
                Text(
                    "It reaches only films and training sets you have opened in Studio. What it reads goes to the "
                        + "company behind that app, including your script, shot text, captions and pictures."
                )
                .font(.callout).foregroundStyle(StudioStyle.supportingText)
                if let bundle = Bundle.main.url(forResource: "ConceptStudio", withExtension: "mcpb") {
                    Button("Add to Claude…") { Task { await add(bundle) } }
                        .help("Opens Claude, which asks before installing the connector.")
                }
                if let command = Bundle.main.executablePath {
                    LabeledContent("Command") { copyable(command) }
                    LabeledContent("Argument") { copyable("mcp") }
                    Text("For another app, add a local MCP server of type STDIO with this command and argument.")
                        .font(.callout).foregroundStyle(StudioStyle.supportingText)
                }
                if let note { Text(note).font(.callout) }
            }
        }
    }

    private func copyable(_ text: String) -> some View {
        HStack {
            Text(text).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        }
    }

    private func add(_ bundle: URL) async {
        guard let claude = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.claude) else {
            note = "Claude isn’t installed on this Mac. Get it from claude.com/download, then try again."
            return
        }
        do {
            _ = try await NSWorkspace.shared.open([bundle], withApplicationAt: claude, configuration: .init())
            note = "Finish in Claude: review the connector there and choose Install."
        } catch { note = StudioSession.describe(error) }
    }
}
