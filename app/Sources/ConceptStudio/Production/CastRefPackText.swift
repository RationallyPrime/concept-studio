import ConceptCore
import SwiftUI

/// RefPack text being written on an asset's page.
struct RefPackDraft: Equatable {
    var text = ""
    /// The saved text it was written over. Saving is refused when something else is saved by then.
    var basis = ""

    var words: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The saved text changed. Words typed and not yet saved stay, also when Undo changes what is saved.
    mutating func follow(_ saved: String, from old: String) {
        if words.isEmpty || words == old.trimmingCharacters(in: .whitespacesAndNewlines) { text = saved }
        if words == saved.trimmingCharacters(in: .whitespacesAndNewlines) { basis = saved }
    }
}

extension StudioSession {
    /// False when the text wasn't saved. If something newer is there, the person is asked which to keep, and `draft`
    /// follows the choice.
    @discardableResult
    func saveRefPackText(_ text: String, draft: Binding<RefPackDraft>, of asset: ProductionAsset) -> Bool {
        guard var current = production, current.assets.contains(where: { $0.id == asset.id }) else { return false }
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try current.saveDescription(words, replacing: draft.wrappedValue.basis, of: asset.id)
            draft.wrappedValue.basis = words
            production = current
            return true
        } catch {
            show(error, keepSaved: { [weak self] in
                guard let saved = self?.production?.assets.first(where: { $0.id == asset.id })?.description
                else { return }
                draft.wrappedValue = RefPackDraft(text: saved, basis: saved)
            })
            return false
        }
    }
}

/// The text an asset's RefPack carries into shots: typed by the person, or written by the captioner over it.
struct CastRefPackText: View {
    let session: StudioSession
    let project: ProductionProject
    let asset: ProductionAsset
    let buildEntry: ReferenceLibraryEntry?
    /// The page's, because rebuilding the RefPack uses what is typed here.
    @Binding var draft: RefPackDraft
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
                title: "RefPack text", text: $draft.text, readOnly: false, rewriter: rewriter,
                placeholder: "Leave empty for the captioner to write when you build"
            )
            .field(height: 76)
            HStack(spacing: 10) {
                let isBlank = draft.words.isEmpty
                let hasMedia = !captionerMedia.visuals.isEmpty || captionerMedia.audio != nil
                Button(isBlank ? "Write with captioner" : "Rewrite with captioner", systemImage: "sparkles") {
                    rewrite()
                }
                .disabled(writing || session.busy || !hasMedia)
                if draft.words != trimmed(asset.description) {
                    Button("Save text") { save(draft.text) }
                        .disabled(writing)
                }
                if writing { ProgressView().controlSize(.small) }
            }
            if !errorText.isEmpty { StudioNotice(errorText, symbol: "exclamationmark.triangle") }
        }
        .onChange(of: asset.description, initial: true) { oldValue, newValue in
            draft.follow(newValue, from: oldValue)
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
            userNotes: draft.text,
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
                if !replaced { draft.text = written }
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
        session.saveRefPackText(value, draft: $draft, of: asset)
    }
}
