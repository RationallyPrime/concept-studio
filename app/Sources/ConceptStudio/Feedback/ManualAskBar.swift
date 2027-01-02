import SwiftUI

/// The screen the manual was opened from.
@MainActor @Observable
final class ManualPlace {
    var screen = ""
}

/// “How do I…”, above the manual. One question and one answer, with the part of the manual it came from.
struct ManualAskBar: View {
    let place: ManualPlace
    let read: (String) -> Void
    var session: StudioSession? = StudioNavigator.shared.session
    @State private var question = ""
    @State private var answer: ManualAnswer?
    @State private var error: String?
    @State private var task: Task<Void, Never>?

    var body: some View {
        if let session {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    TextField("How do I…", text: $question).textFieldStyle(.roundedBorder)
                        .onSubmit { ask(session) }
                    Button("Ask") { ask(session) }
                        .disabled(question.isBlank || task != nil || session.demoMode)
                    if let task {
                        ProgressView().controlSize(.small)
                        Button("Cancel") { task.cancel() }
                    }
                }
                Text(session.demoMode ? "Close the demo to ask a model. The manual below needs none."
                    : "Sends your question and parts of this manual to a model. "
                    + session.providerNotice(for: .answerHelp))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let answer { shown(answer) }
                if let error { FailureNotice(error) }
            }
            .padding(12)
        }
    }

    private func shown(_ answer: ManualAnswer) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView {
                Text(verbatim: answer.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 200).fixedSize(horizontal: false, vertical: true)
            if let section = answer.section {
                Button("Read “\(section.title)” in the manual") { read(section.anchor) }.buttonStyle(.link)
            }
        }
    }

    private func ask(_ session: StudioSession) {
        let asked = question, screen = place.screen
        guard !asked.isBlank, task == nil, !session.demoMode else { return }
        error = nil
        answer = nil
        task = Task {
            defer { task = nil }
            do {
                answer = try await session.answerHelp(asked, screen: screen)
            } catch {
                if !Task.isCancelled { self.error = StudioSession.describePromptError(error) }
            }
        }
    }
}
