import ConceptCore
import SwiftUI

/// The Improve prompt… button, with its way back. The direction changes only when a rewrite arrives for the words
/// that are still there.
struct ImprovePromptControls: View {
    let session: StudioSession
    @Binding var direction: String
    /// The words a rewrite or a suggestion replaced.
    @Binding var previous: String?
    var film: ProductionProject?
    let request: @MainActor () async throws -> PicturePrompt.Request
    @State private var task: Task<Void, Never>?
    @State private var error: String?

    private var unavailable: String? {
        session.promptModelUnavailableReason(for: .improvePicturePrompt)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button(task == nil ? "Improve prompt…" : "Improving…") { improve() }
                    .disabled(direction.isBlank || task != nil || unavailable != nil)
                    .help("A model looks at your pictures and rewrites the direction. Read it before making a picture.")
                if let task {
                    ProgressView().controlSize(.small)
                    Button("Cancel") { task.cancel() }
                }
                if let old = previous {
                    Button("Undo rewrite") {
                        direction = old
                        previous = nil
                    }
                }
            }
            Group {
                Text(unavailable ?? "Sends your direction and its pictures, made smaller. "
                    + session.providerNotice(for: .improvePicturePrompt))
                ForEach(session.mediaNotes(for: .improvePicturePrompt), id: \.self) { Text($0) }
            }
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let error { FailureNotice(error) }
        }
        .onDisappear { task?.cancel() }
    }

    private func improve() {
        let written = direction
        error = nil
        task = Task {
            defer { task = nil }
            do {
                let rewrite = try await session.improvedPicturePrompt(written, gathering: request, film: film)
                try Task.checkCancellation()
                guard direction == written else {
                    error = "The direction changed while it was being rewritten, so it was left as it is."
                    return
                }
                previous = written
                direction = rewrite
            } catch {
                if !Task.isCancelled { self.error = StudioSession.describePromptError(error) }
            }
        }
    }
}
