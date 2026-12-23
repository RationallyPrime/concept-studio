import SwiftUI

/// Records what the director thinks of a take, and says when its cast has changed since.
struct TakeVerdictPanel: View {
    let project: ProductionProject
    let sceneID: String
    let take: TakeRecord
    let readOnly: Bool
    let saved: () -> Void
    @State private var history: [TakeVerdict] = []
    @State private var changed: [String]?
    @State private var reason = ""
    @State private var problem: String?

    private var standing: TakeVerdict? {
        history.last.flatMap { $0.decision == .undecided ? nil : $0 }
    }

    private var hasReason: Bool {
        !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Verdict").font(.callout.weight(.semibold))
            if let standing {
                Label(
                    standing.decision == .approved ? "Approved" : "Rejected",
                    systemImage: standing.decision == .approved ? "hand.thumbsup" : "hand.thumbsdown"
                ).font(.callout)
                if !standing.reason.isEmpty {
                    Text(standing.reason).font(.callout).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button("Take back") { record(.undecided) }.disabled(readOnly)
            } else {
                TextField("Reason", text: $reason, prompt: Text("What works, or what’s wrong"), axis: .vertical)
                    .lineLimit(1 ... 4)
                HStack {
                    Button("Approve") { record(.approved) }
                    Button("Reject") { record(.rejected) }.disabled(!hasReason)
                        .help(hasReason ? "" : "Say what is wrong with this take.")
                }.disabled(readOnly)
            }
            if let problem { StudioNotice(problem, symbol: "exclamationmark.triangle") }
            ForEach(changed ?? [], id: \.self) { change in
                Label(change, systemImage: "clock.arrow.circlepath")
                    .font(.callout).foregroundStyle(InstantPrint.attentionText)
                    .help("This take keeps what it was made with. Render again only if you want the new version.")
            }
        }
        .task(id: take.id) { load() }
    }

    private func load() {
        reason = ""
        changed = project.changedAppearances(since: take)
        do {
            history = try project.verdicts(sceneID: sceneID, take: take)
            problem = nil
        } catch {
            history = []
            problem = StudioSession.describe(error)
        }
    }

    private func record(_ decision: TakeVerdict.Decision) {
        do {
            try project.addVerdict(decision, reason: reason, sceneID: sceneID, take: take)
            load()
            saved()
        } catch { problem = StudioSession.describe(error) }
    }
}
