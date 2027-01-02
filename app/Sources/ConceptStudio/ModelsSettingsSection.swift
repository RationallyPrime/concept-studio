import ConceptCore
import SwiftUI

/// The one Models menu: every job a model does in Studio, what it uses now and which account pays.
struct ModelsSettingsSection: View {
    @Bindable var session: StudioSession
    @Binding var failure: String?
    /// Rows that start open, for offscreen renders.
    var opened: Set<ModelJob> = []
    @State private var connected: Set<ModelAccount> = []

    var body: some View {
        StudioSection(
            title: "Models",
            subtitle: "Every job a model does in Studio, the model it uses now and the account that pays for it."
        ) {
            Form {
                Picker("Account for every job", selection: $session.mainAccount) {
                    ForEach(ProviderChoices.accounts, id: \.self) { Text(ProviderChoices.title($0)).tag($0) }
                }
                Picker("Size", selection: $session.modelTier) {
                    ForEach(ModelTier.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                }
                .pickerStyle(.segmented)
            }
            .formStyle(.columns)
            note("Medium is our pick for each job. Small and Large move every job one step down or up at the same "
                + "lab. A job with a model of its own stays on it.")
            if let size = session.models.sizeNote(session.modelTier, on: session.mainAccount) { note(size) }
            if let film = session.production {
                Picker("Send “\(film.name)” to AI labs", selection: Binding(
                    get: { session.filmSharing[film.id] }, set: { session.filmSharing[film.id] = $0 }
                )) {
                    Text("Ask first").tag(Bool?.none)
                    Text("Send").tag(Bool?.some(true))
                    Text("Don’t send").tag(Bool?.some(false))
                }
                .fixedSize()
                note("Studio asks once for each film and keeps the answer on this Mac. Your own server isn’t a lab, "
                    + "so jobs that use it always run.")
            }
            ForEach(ModelJob.Group.allCases, id: \.self) { group in
                Text(group.rawValue).font(.headline).padding(.top, 8)
                ForEach(ModelJob.allCases.filter { $0.group == group }, id: \.self) { job in
                    row(job)
                    Divider()
                }
            }
        }
        .disabled(session.demoMode)
        .task(id: session.providerCredentialRevision) { readAccounts() }
        .onChange(of: session.openRouter.isConnected) { readAccounts() }
        .onChange(of: session.customBaseURL) { readAccounts() }
    }

    @ViewBuilder private func row(_ job: ModelJob) -> some View {
        if job.isChosenFromList {
            ModelJobRow(
                session: session, job: job, failure: $failure,
                connected: connected.contains(session.model(for: job).account), expanded: opened.contains(job)
            )
        } else {
            FixedModelRow(session: session, job: job, connected: connected, expanded: opened.contains(job))
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(StudioStyle.supportingText)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func readAccounts() {
        guard !session.demoMode else { return connected = Set(ProviderChoices.accounts) }
        connected = Set(ProviderChoices.accounts.filter(session.hasSavedKey))
    }
}

extension StudioSession {
    /// A key is saved for it, or for your own server an address. A plan is checked where it is shown.
    func hasSavedKey(_ account: ModelAccount) -> Bool {
        if account == .ownServer { return !customBaseURL.isBlank }
        guard let name = account.keyName else { return false }
        return (try? secrets.read(name))?.isBlank == false
    }
}

/// The name of a job, what it uses now, and the choices once opened.
struct ModelRowFrame<Choices: View>: View {
    let title: String
    let summary: String
    let notes: [String]
    @Binding var expanded: Bool
    @ViewBuilder let choices: () -> Choices

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).fixedSize(horizontal: false, vertical: true)
                    Text(summary).font(.callout).foregroundStyle(StudioStyle.supportingText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button(expanded ? "Done" : "Change…") { expanded.toggle() }
                    .accessibilityLabel("\(expanded ? "Done changing" : "Change") \(title)")
            }
            ForEach(notes, id: \.self) {
                Text($0).font(.callout).foregroundStyle(StudioStyle.supportingText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if expanded {
                VStack(alignment: .leading, spacing: 8) { choices() }.padding(.top, 4)
            }
        }
    }
}
