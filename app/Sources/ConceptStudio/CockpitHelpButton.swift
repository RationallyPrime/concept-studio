import ConceptCore
import SwiftUI

struct CockpitHelpButton: View {
    let session: StudioSession
    let station: H3CockpitStation
    var field: H3CockpitField?
    var directAsk = false
    let value: (H3CockpitField) -> JSONValue?

    @State private var showingHelp = false
    @State private var asking = false
    @State private var question = ""
    @State private var answer: String?
    @State private var problem: String?
    @State private var task: Task<Void, Never>?

    private var context: CockpitHelpContext {
        CockpitHelpContext(station: station, field: field, value: value)
    }

    var body: some View {
        let title = field?.label ?? station.title
        trigger(title)
            .sheet(isPresented: $showingHelp, onDismiss: dismiss) {
                let information = context
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(title).font(InstantPrint.display(size: 21)).accessibilityAddTraits(.isHeader)
                            Spacer()
                            Button("Done") { showingHelp = false }.keyboardShortcut(.cancelAction)
                        }
                        Text(information.help)
                        if let tip = information.tip {
                            Text(tip).foregroundStyle(StudioStyle.supportingText)
                        }
                        if asking {
                            composer(information)
                        } else {
                            Button("Ask app agent", systemImage: "bubble.left") { asking = true }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
                }
                .frame(width: 460, height: asking ? 500 : 240)
            }
    }

    @ViewBuilder
    private func trigger(_ title: String) -> some View {
        if directAsk {
            Button("Ask app agent", systemImage: "bubble.left") {
                asking = true
                showingHelp = true
            }
        } else {
            Button("Help for \(title)", systemImage: "info.circle") { showingHelp.toggle() }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .foregroundStyle(StudioStyle.supportingText)
                .help("Help for \(title)")
        }
    }

    private func composer(_ context: CockpitHelpContext) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if session.demoMode {
                Text("Uses offline app help.")
                    .foregroundStyle(StudioStyle.supportingText)
            } else {
                Text(
                    "Only your question and the context below go to the app agent. "
                        + "Leave private details out of your question."
                )
                .foregroundStyle(StudioStyle.supportingText)
                Text(session.assistantProviderNotice).foregroundStyle(StudioStyle.supportingText)
            }
            Text("Context shared with the app agent").font(.subheadline.weight(.semibold))
            ScrollView {
                Text(verbatim: context.preview)
                    .font(.caption)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 150)
            TextField("Your question", text: $question, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(2 ... 4)
                .disabled(task != nil)
            HStack {
                Button("Send") { send(context) }
                    .buttonStyle(.borderedProminent)
                    .disabled(task != nil || question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if task != nil { ProgressView("Waiting for the app agent…").controlSize(.small) }
            }
            if let answer {
                Text(verbatim: answer).textSelection(.enabled)
            }
            if let problem { StudioNotice(problem, symbol: "exclamationmark.triangle") }
        }
    }

    private func send(_ context: CockpitHelpContext) {
        let requestQuestion = question
        answer = nil
        problem = nil
        task = Task {
            do {
                let reply = try await session.askCockpitHelp(context, question: requestQuestion)
                try Task.checkCancellation()
                answer = reply
            } catch {
                if !Task.isCancelled { problem = StudioSession.describe(error) }
            }
            if !Task.isCancelled { task = nil }
        }
    }

    private func dismiss() {
        task?.cancel()
        task = nil
        asking = false
        question = ""
        answer = nil
        problem = nil
    }
}
