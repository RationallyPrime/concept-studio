import SwiftUI

/// Under a failure Studio doesn't know: ask a model what it means, and open the setting it names.
struct FailureExplainer: View {
    let failure: String
    var opened: () -> Void = {}
    var session: StudioSession? = StudioNavigator.shared.session
    @State private var sent = ""
    @State private var meaning: FailureMeaning?
    @State private var error: String?
    @State private var task: Task<Void, Never>?
    @State private var showingSent = false

    var body: some View {
        if let session, !session.demoMode {
            VStack(alignment: .leading, spacing: 6) {
                if let meaning {
                    shown(meaning)
                } else {
                    HStack {
                        Button(task == nil ? "Ask what this means" : "Asking…") { ask(session) }
                            .disabled(task != nil || sent.isEmpty)
                        if let task {
                            ProgressView().controlSize(.small)
                            Button("Cancel") { task.cancel(); self.task = nil }
                        }
                    }
                    note("Sends the error to a model, without the keys, paths and words of yours that Studio "
                        + "recognises. " + session.providerNotice(for: .explainFailure))
                    DisclosureGroup("What is sent", isExpanded: $showingSent) {
                        ScrollView {
                            Text(verbatim: sent).font(.caption.monospaced()).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 110).fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.callout)
                }
                if let error { StudioNotice(error, symbol: "exclamationmark.triangle") }
            }
            .task(id: failure) {
                // An answer still on its way is about the failure before this one.
                task?.cancel()
                task = nil
                meaning = nil
                error = nil
                sent = session.textToExplain(failure)
            }
        }
    }

    @ViewBuilder private func shown(_ meaning: FailureMeaning) -> some View {
        ForEach([meaning.meaning, meaning.next].filter { !$0.isEmpty }, id: \.self) {
            Text(verbatim: $0).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        if let fix = meaning.fix { FailureFixButton(fix: fix, opened: opened) }
        note("A model’s reading of the error. It can be wrong.")
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func ask(_ session: StudioSession) {
        error = nil
        task = Task {
            do {
                let answer = try await session.explainFailure(sent)
                try Task.checkCancellation()
                meaning = answer
            } catch {
                if !Task.isCancelled { self.error = StudioSession.describePromptError(error) }
            }
            // When the failure changed, `task` may already be a newer request.
            if !Task.isCancelled { task = nil }
        }
    }
}
