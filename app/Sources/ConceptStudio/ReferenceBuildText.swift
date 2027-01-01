import ConceptCore
import SwiftUI

/// The text a new RefPack is built with. Only the button here replaces words that are already in the field.
struct ReferenceBuildText: View {
    let session: StudioSession
    @Binding var config: ConceptReferenceConfig
    /// The sheet's, because it waits for the writing before it builds, and shows what went wrong.
    @Binding var drafting: Bool
    @Binding var errorText: String
    let name: String
    let visualInputs: [ReferenceAssetBuildInput]
    let audioInput: ReferenceAssetBuildInput?
    let building: Bool
    @State private var rewriter = ShotWritingRewriter()

    var body: some View {
        StudioSection(
            title: "RefPack text",
            subtitle: "What you write here goes into the RefPack word for word, and every shot reuses it. If you "
                + "leave it empty, the captioner writes it from the media when you build."
        ) {
            ShotWritingEditor(
                title: "RefPack text", text: $config.referenceDescription, readOnly: false, rewriter: rewriter,
                placeholder: "Leave empty for the captioner to write"
            )
            .field(height: 76)
            HStack(spacing: 10) {
                let isBlank = config.referenceDescription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                Button(isBlank ? "Write with captioner" : "Rewrite with captioner", systemImage: "sparkles") {
                    write()
                }
                .disabled(drafting || building || session.busy || (visualInputs.isEmpty && audioInput == nil))
                if drafting { ProgressView().controlSize(.small) }
            }
        }
    }

    private func write() {
        drafting = true
        errorText = ""
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        rewriter.focus()
        session.writeRefPackDescription(
            name: trimmedName.isEmpty ? config.role.displayName : trimmedName,
            role: config.role,
            userNotes: config.referenceDescription,
            sampleURLs: visualInputs.map(\.fileURL),
            audioURL: audioInput?.fileURL,
            apply: { written in
                drafting = false
                if !rewriter.replace(with: written) { config.referenceDescription = written }
            },
            onFailure: { error in
                drafting = false
                errorText = error
            },
            onCancelled: { drafting = false }
        )
    }
}
