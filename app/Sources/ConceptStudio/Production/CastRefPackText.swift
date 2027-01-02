import ConceptCore
import SwiftUI

/// The text an asset's RefPack carries into shots: typed by the person, or written by the captioner over it.
struct CastRefPackText: View {
    let session: StudioSession
    let project: ProductionProject
    let asset: ProductionAsset
    let buildEntry: ReferenceLibraryEntry?
    /// The page's, because rebuilding the RefPack uses what is typed here.
    @Binding var text: String
    /// The saved text that `text` started from.
    @State private var basis = ""
    @State private var writing = false
    @State private var errorText = ""
    @State private var rewriter = ShotWritingRewriter()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("RefPack text").font(.headline)
                Text("Goes into the RefPack word for word. Every shot with the RefPack reuses it.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ShotWritingEditor(
                title: "RefPack text", text: $text, readOnly: false, rewriter: rewriter,
                placeholder: "Leave empty for the captioner to write when you build"
            )
            .field(height: 76)
            HStack(spacing: 10) {
                let isBlank = trimmed(text).isEmpty
                let hasMedia = !captionerMedia.visuals.isEmpty || captionerMedia.audio != nil
                Button(isBlank ? "Write with captioner" : "Rewrite with captioner", systemImage: "sparkles") {
                    rewrite()
                }
                .disabled(writing || session.busy || !hasMedia)
                if trimmed(text) != trimmed(asset.description) {
                    Button("Save text") { save(text) }
                        .disabled(writing)
                }
                if writing { ProgressView().controlSize(.small) }
            }
            if !errorText.isEmpty { StudioNotice(errorText, symbol: "exclamationmark.triangle") }
        }
        .onChange(of: asset.description, initial: true) { oldValue, newValue in
            // Text typed and not yet saved stays, also when Undo changes what is saved.
            if trimmed(text).isEmpty || trimmed(text) == trimmed(oldValue) {
                text = newValue
                basis = newValue
            }
            if trimmed(text) == trimmed(newValue) { basis = newValue }
        }
    }

    private var captionerMedia: (visuals: [URL], audio: URL?) {
        let pictures = asset.pictures.compactMap { try? $0.source(in: project.directory) }
        let visuals = pictures.isEmpty
            ? (buildEntry?.rebuildRequest?.visualInputs.map(\.fileURL) ?? [])
            : pictures
        if visuals.isEmpty, let clip = asset.clip, let url = try? clip.source(in: project.directory) {
            return clip.excerpt.kind == .sound ? ([], url) : ([url], nil)
        }
        return (visuals, buildEntry?.rebuildRequest?.audioInput?.fileURL)
    }

    private func trimmed(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func rewrite() {
        errorText = ""
        writing = true
        let media = captionerMedia
        let saved = asset.description
        rewriter.focus()
        session.writeRefPackDescription(
            name: asset.name,
            role: asset.role,
            userNotes: text,
            sampleURLs: media.visuals,
            audioURL: media.audio,
            apply: { written in
                writing = false
                let written = trimmed(written)
                // Undo takes back what was saved along with the words on screen.
                let replaced = rewriter.replace(
                    with: written,
                    undo: { save(saved) },
                    redo: { save(written) }
                )
                if !replaced { text = written }
                save(written)
            },
            onFailure: { error in
                writing = false
                errorText = error
            },
            onCancelled: { writing = false }
        )
    }

    private func save(_ value: String) {
        guard var current = session.production, current.id == project.id else { return }
        do {
            try current.saveDescription(trimmed(value), replacing: basis, of: asset.id)
            basis = trimmed(value)
            session.production = current
        } catch { session.show(error) }
    }
}
