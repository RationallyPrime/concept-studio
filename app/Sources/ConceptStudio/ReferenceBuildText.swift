import ConceptCore
import SwiftUI

/// The text a new RefPack is built with: the person's notes, or what the captioner wrote over them.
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
    /// The chosen source files. Text written from other files is no longer the captioner's word on these.
    let sources: [URL?]
    @State private var rewriter = ShotWritingRewriter()
    /// What the captioner wrote here, so that Undo and Redo know whose text they bring back.
    @State private var captionerTexts: Set<String> = []

    var body: some View {
        StudioSection(
            title: "RefPack text (optional notes)",
            subtitle: "Leave blank to have the captioner write it from the media on build, or enter notes for the "
                + "captioner to rewrite. Reused automatically in every shot."
        ) {
            ShotWritingEditor(
                title: "RefPack text", text: text, readOnly: false, rewriter: rewriter,
                placeholder: "Optional notes for the captioner"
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
        .onChange(of: sources) { _, _ in
            config.descriptionAuthoredByCaptioner = false
            captionerTexts = []
        }
    }

    private var text: Binding<String> {
        Binding(
            get: { config.referenceDescription },
            set: { newValue in
                guard newValue != config.referenceDescription else { return }
                config.referenceDescription = newValue
                // Undo and Redo bring back a captioner's text as the captioner's.
                config.descriptionAuthoredByCaptioner = captionerTexts.contains(newValue)
            }
        )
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
                if config.descriptionAuthoredByCaptioner { captionerTexts.insert(config.referenceDescription) }
                captionerTexts.insert(written)
                if !rewriter.replace(with: written) { config.referenceDescription = written }
                config.descriptionAuthoredByCaptioner = true
            },
            onFailure: { error in
                drafting = false
                errorText = error
            },
            onCancelled: { drafting = false }
        )
    }
}
