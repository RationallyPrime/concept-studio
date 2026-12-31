import ConceptCore
import SwiftUI

/// A job whose model comes from our list unless the user gives it another.
struct ModelJobRow: View {
    @Bindable var session: StudioSession
    let job: ModelJob
    @Binding var failure: String?
    var connected = true
    @State var expanded = false
    @State private var serverModels: [ProviderModelChoice] = []
    @State private var refreshing = false

    private var choice: JobModel {
        session.model(for: job)
    }

    var body: some View {
        ModelRowFrame(title: job.title, summary: summary, notes: notes, expanded: $expanded) {
            Form {
                Picker("Account", selection: account) {
                    Text("Same as every job (\(ProviderChoices.title(session.mainAccount)))")
                        .tag(ModelAccount?.none)
                    ForEach(ProviderChoices.accounts, id: \.self) {
                        Text(ProviderChoices.title($0)).tag(ModelAccount?.some($0))
                    }
                }
                if choice.account == .chatgpt {
                    ChatGPTModelPicker(title: "Model", model: model, models: session.chatGPT.availableModels)
                } else {
                    ProviderModelPicker(
                        title: "Model", providerKind: choice.kind, model: model, choices: offered,
                        isRefreshing: refreshing, refresh: { Task { await refresh() } }
                    )
                }
            }
            .formStyle(.columns)
            if session.modelChoices[job] != nil {
                Button("Use our pick") { session.chooseAccount(nil, for: job) }
            }
        }
        .task(id: expanded && choice.account == .chatgpt ? session.chatGPT.selectedAccountID ?? "" : nil) {
            if expanded, choice.account == .chatgpt { await session.loadShotPromptChatGPTModels() }
        }
    }

    private var account: Binding<ModelAccount?> {
        Binding(get: { session.modelChoices[job]?.account }, set: { session.chooseAccount($0, for: job) })
    }

    private var model: Binding<String> {
        Binding(
            get: { session.modelChoices[job]?.model ?? choice.model },
            set: { session.chooseModel($0, for: job) }
        )
    }

    private var summary: String {
        let name = choice.model.isEmpty
            ? "No model chosen" : session.models.name(of: choice.model, on: choice.account)
        var parts = [name, ProviderChoices.title(choice.account)]
        if choice.account == .chatgpt, !session.chatGPTReady {
            parts.append("Not signed in")
        } else if choice.account != .chatgpt, !connected {
            parts.append("Not connected")
        }
        return parts.joined(separator: " · ")
    }

    private var notes: [String] {
        var notes: [String] = []
        let name = session.models.name(of: choice.model, on: choice.account)
        if job == .caption {
            notes.append("Also compares captions and describes regularisation pictures.")
            if let kept = session.project?.job.endpoints?.captioner.model, !session.demoMode {
                let was = session.models.name(of: kept, on: session.captionerAccount)
                notes.append("The open project keeps \(was). This choice is for new projects.")
            }
        }
        if job.sendsClips, !choice.model.isEmpty {
            let takes = session.models.traits(for: choice.model, on: choice.account).takes
            if session.models.seesFrames(choice.model, on: choice.account) {
                notes.append("\(name) sees still frames from a clip and won't hear it.")
            } else if let takes, !takes.contains(.sound) {
                notes.append("\(name) doesn't hear the sound of a clip.")
            }
        }
        if choice.account != session.mainAccount, session.modelChoices[job]?.model == nil,
           let size = session.models.sizeNote(session.modelTier, on: choice.account) {
            notes.append(size)
        }
        return notes
    }

    /// Our models on the account, then what the account's own list says can do this job.
    private var offered: [ProviderModelChoice] {
        let account = choice.account
        let ours = session.models.models(on: account).compactMap { model in
            model.id(on: account).map {
                ProviderModelChoice(id: $0, displayName: model.name, inputModalities: nil)
            }
        }
        let found = account == .ownServer
            ? serverModels : session.providerModelChoices[session.providerModelCacheKey(for: choice.kind)] ?? []
        let able = job.sendsPictures
            ? ProviderModelCatalog.forCaptioning(found, includesVideo: needsVideo, on: account)
            : ProviderModelCatalog.forWriting(found)
        return ours + able.filter { found in !ours.contains { $0.id == found.id } }
    }

    private var needsVideo: Bool {
        (job == .caption || job == .captionReview)
            && session.project?.images.contains { Sources.isVideo(Sources.suffix(of: $0.id)) } == true
    }

    private func refresh() async {
        refreshing = true
        defer { refreshing = false }
        do {
            let models = try await session.checkSavedProviderKey(for: choice.kind)
            if choice.account == .ownServer { serverModels = models }
        } catch is CancellationError {
            return
        } catch {
            failure = StudioSession.describe(error)
        }
    }
}
