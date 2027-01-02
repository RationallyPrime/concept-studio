import ConceptCore
import SwiftUI

struct FilmSetupButton: View {
    let session: StudioSession
    var operation: FilmSetup.Operation = .take(publish: false, long: false)
    var route: ServerlessRenderRoute = .fl2va
    /// The one provider a voice needs. A key for another provider does not count as ready.
    var voice: VoiceCastingProvider?
    var label = "Set up filmmaking"
    var onReturn: () -> Void = {}
    var transport: any HTTPTransport = URLSessionTransport(timeout: 15)
    @State private var showing = false

    var body: some View {
        Button(label) { showing = true }
            .disabled(session.demoMode || session.busy)
            .sheet(isPresented: $showing, onDismiss: onReturn) {
                FilmSetupView(
                    session: session, operation: operation, route: route, voice: voice, transport: transport
                )
            }
    }
}

/// What a paid job still needs before it can be sent, with the way to fix it.
struct RenderAccounts: View {
    let session: StudioSession
    let operation: FilmSetup.Operation
    let route: ServerlessRenderRoute
    var transport: (any HTTPTransport)?

    var body: some View {
        let remaining = session.filmSetup(for: route).outstanding(for: operation)
        let transport = transport ?? session.filmAccounts.web
        VStack(alignment: .leading, spacing: 8) {
            if !remaining.isEmpty {
                ForEach(remaining, id: \.self) { Label($0.title, systemImage: "circle.dotted") }
                FilmSetupButton(session: session, operation: operation, route: route, transport: transport)
            }
        }
        .task(id: session.gpu.runpodKeyFingerprint + String(session.providerCredentialRevision)) {
            await session.loadFilmConnections(operation)
            await session.filmAccounts.refresh(session, route: route, transport: transport)
        }
    }
}

struct FilmSetupView: View {
    @Bindable var session: StudioSession
    let operation: FilmSetup.Operation
    let route: ServerlessRenderRoute
    var voice: VoiceCastingProvider?
    var transport: any HTTPTransport = URLSessionTransport(timeout: 15)
    @Environment(\.dismiss) private var dismiss
    @State private var expanded: FilmSetup.Requirement?
    @State private var revision = 0
    @State private var failure: String?
    @State private var imageProvider = "openai"
    @State private var training = FilmSetup()
    @State private var voiceKey = FilmSetup.State.missing
    @State private var plansAnswered = false

    private var forTraining: Bool {
        if case .training = operation { return true }
        return false
    }

    var body: some View {
        let setup = currentSetup
        let required = setup.requirements(for: operation)
        let remaining = setup.outstanding(for: operation)
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text(forTraining ? "Set up training" : "Set up filmmaking").font(.title.bold())
                Spacer()
                ScreenHelpButton(screen: forTraining ? .training : .filmSetup)
            }
            Text("Connect your own accounts. You can leave here at any time and return to the same setup.")
                .foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(heading).font(.headline)
                    ForEach(required, id: \.self) { row($0, setup: setup) }
                    if case .take = operation {
                        Text(Self.price(for: route)).font(.callout).foregroundStyle(.secondary)
                    }
                    if forTraining {
                        Text("Checking accounts does not rent a GPU. Review your dataset and rental before starting.")
                            .font(.callout).foregroundStyle(.secondary)
                        if !required.contains(.publishing) {
                            Text("Optional for local training data").font(.headline)
                            row(.publishing, setup: setup)
                        }
                    } else {
                        Text("When you need them").font(.headline).padding(.top, 10)
                        AIPlansDisclosure(preferences: session.preferences)
                        ForEach(FilmSetup.Requirement.allCases.filter { !required.contains($0) }, id: \.self) {
                            row($0, setup: setup)
                        }
                    }
                }.padding(3)
            }
            if let failure { FailureNotice(failure) }
            Divider()
            HStack {
                Button("Check again") { revision += 1 }
                Spacer()
                Text(remaining.isEmpty ? "Accounts ready" : "\(remaining.count) left to check")
                Button(remaining.isEmpty ? "Done" : "Continue later") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .frame(width: 600, height: 572).padding(24)
        .task {
            if forTraining { await session.loadHuggingFace() } else { await session.loadFilmConnections(
                operation,
                all: true
            ) }
        }
        .onDisappear {
            guard !forTraining else { return }
            session.chatGPT.cancelSignIn()
            session.openRouter.cancel()
        }
        .onAppear { if voice != nil { expanded = .picture } }
        .task(id: revision) {
            readVoiceKey()
            if forTraining {
                training = session.gpu.trainingAccountChecks
                let checked = await session.gpu.checkTrainingAccounts(transport: transport)
                if !Task.isCancelled { training = checked }
            } else {
                await session.filmAccounts.refresh(session, route: route, transport: transport, recheck: revision > 0)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            revision += 1
        }
        .onChange(of: session.demoMode) { if session.demoMode { dismiss() } }
        .chatGPTPlanNotice(session)
        .onChange(of: session.gpu.runpodKeyFingerprint) { revision += 1 }
        .onChange(of: session.providerCredentialRevision) { revision += 1 }
        .onChange(of: session.huggingFace.status) { if forTraining { revision += 1 } }
        .onChange(of: session.gpu.baseModel) { if forTraining { revision += 1 } }
        .onChange(of: operation) { if forTraining { revision += 1 } }
        .onChange(of: session.promptKeyAccount) { session.filmAccounts.readLocalKeys(session) }
        .onChange(of: session.openRouter.isConnected) { session.filmAccounts.readLocalKeys(session) }
    }

    private var currentSetup: FilmSetup {
        if forTraining { return training }
        var setup = session.filmSetup(for: route)
        if voice != nil { setup.states[.picture] = voiceKey }
        return setup
    }

    private func readVoiceKey() {
        guard let account = voice?.keyProvider?.rawValue, !session.demoMode else { return }
        let saved = (try? session.secrets.read(account)) ?? ""
        voiceKey = saved.isBlank ? .missing : .met
    }

    private var heading: String {
        if let voice { return "For \(voice.displayName) voices" }
        return switch operation {
        case .training: "Before renting a training GPU"
        case .take: "For your serverless take"
        case .refPack: "For your RefPack"
        case .prompt: "For writing prompts"
        case .picture: "For making pictures"
        }
    }

    static func price(for route: ServerlessRenderRoute) -> String {
        let minutes = (route.timeout / 60).formatted(.number.precision(.fractionLength(0 ... 1)))
        return "Allow several minutes for a first take. Queue and startup times vary. "
            + "At up to \(StudioMoney.perHour(route.maximumRate)), 5 minutes of execution cost up to "
            + "\(StudioMoney.format(route.maximumRate / 12)). Execution stops after \(minutes) minutes. "
            + ComputePresentation.serverlessExtras
    }

    private func row(_ item: FilmSetup.Requirement, setup: FilmSetup) -> some View {
        let state = setup.states[item] ?? .missing
        let title = item == .picture ? voice.map { "\($0.displayName) · Read lines aloud" } ?? item.title
            : forTraining ? item.trainingTitle : item.title
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                expanded = expanded == item ? nil : item
                failure = nil
            } label: {
                HStack {
                    Image(systemName: state == .met ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(state == .met ? Color.green : Color.secondary)
                    Text(title).fontWeight(.medium)
                    Spacer()
                    Text(state.label).foregroundStyle(.secondary)
                    Image(systemName: expanded == item ? "chevron.up" : "chevron.down")
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
                .accessibilityLabel(title)
                .accessibilityValue(state.label)
            if case let .unknown(reason) = state {
                Text(FailureExplanation.summary(reason)).font(.callout).foregroundStyle(.secondary).help(reason)
            }
            if expanded == item { controls(item, setup: setup) }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder private func controls(_ item: FilmSetup.Requirement, setup: FilmSetup) -> some View {
        switch item {
        case .runPod:
            Text("RunPod provides the computers that render. You pay RunPod directly. "
                + "We may earn a referral fee at no extra cost to you.")
            if session.gpu.provider is RunPodProvider {
                Text("RunPod takes each charge from money you add first. "
                    + "Add some on its site, then come back here.")
                Link("Add money at RunPod", destination: RunPodProvider.billingURL)
            }
            RunPodConnectView(session: session) { revision += 1 }
            Divider()
            HStack {
                Text("Or paste a key.")
                Link("Create an API key", destination: RunPodProvider.apiKeysURL)
            }
            key("runpod", "RunPod API key")
        case .readToken:
            ModelReadingApproval(session: session)
            if !session.pastedReadToken.isEmpty {
                PastedReadToken(session: session) { revision += 1 }
            }
            DisclosureGroup("Paste a read token instead") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Use this if the approval doesn’t work, or to use a private adapter with LTX-2.5. "
                        + "The link opens Hugging Face with the right permissions filled in.")
                    Link("Create a read token", destination: H3VideoVariant.readTokenURL)
                    key(session.gpu.renderTokenKey, "Hugging Face read token")
                }.padding(.top, 8)
            }
        case .modelAccess:
            if forTraining {
                Text("Use the training account to request access. Choose Secure Cloud for gated weights.")
                if let model = session.gpu.exactModelRow, let url = model.huggingFaceURL {
                    Link("Open \(model.displayName) on Hugging Face", destination: url)
                }
            } else if setup.modelGate != .gated {
                Text(setup.modelGate == .open ? "This model is open to everyone. You need no account for it."
                    : "Studio checks this for you. Press Check again if you were offline.")
            } else {
                Text("Hugging Face asks for an account before it shares this model. "
                    + "Open the page for \(route.title), accept the terms there with the same account, "
                    + "then come back here.")
                Link("Render model access", destination: route.modelPageURL)
            }
        case .publishing:
            if forTraining {
                Text("Secure Cloud uses this account for training downloads and publishing. "
                    + "Community Cloud receives no token.")
            } else {
                Text("Needed for takes that use your RefPacks, adapters or large clips, and to publish. Studio keeps "
                    + "those files in your private storage and gives the render worker links that expire.")
                Link("Sign up for Hugging Face", destination: HuggingFaceAuthorization.signUpURL)
            }
            HuggingFaceAccountView(session: session)
        case .prompt:
            Text("Use your own words for a short take. Long takes need a model to write each beat.")
            AIPlansView(preferences: session.preferences) { plansAnswered = $0 }
            ShotPromptSettings(session: session, failure: $failure)
            if session.promptKeyAccount == "chatgpt" {
                ChatGPTSettingsSection(session: session)
            } else if offersPaidKey(setup, item) || session.promptKeyAccount == "vllm" {
                if session.promptKeyAccount == "openrouter" {
                    OpenRouterSettingsSection(session: session)
                }
                key(
                    session.promptKeyAccount,
                    ProviderChoices.title(session.model(for: .writeShotPrompt).account) + " API key"
                )
            } else {
                Text(Self.answerFirst)
            }
        case .picture:
            pictureControls(setup)
        }
    }

    /// The same keys make pictures and read lines aloud. A voice fixes the provider.
    @ViewBuilder private func pictureControls(_ setup: FilmSetup) -> some View {
        Text(voice.map { "This voice needs a \($0.displayName) API key. A ChatGPT plan covers text only." }
            ?? "Choose one API provider. ChatGPT plan sign-in covers text only.")
        AIPlansView(preferences: session.preferences) { plansAnswered = $0 }
        if voice == nil {
            Picker("Image provider", selection: $imageProvider) {
                ForEach(PictureModel.labs, id: \.provider) { Text($0.lab).tag($0.provider.rawValue) }
            }.pickerStyle(.segmented)
        }
        if !offersPaidKey(setup, .picture) {
            Text(Self.answerFirst)
        } else if let voice, let account = voice.keyProvider?.rawValue {
            key(account, voice.displayName + " API key")
        } else {
            key(imageProvider, "Image API key")
        }
    }

    private static let answerFirst = "Answer the question about your AI plans to add a paid key."

    /// A paid key is offered once the plans question is answered. A key that already works can be replaced.
    private func offersPaidKey(_ setup: FilmSetup, _ item: FilmSetup.Requirement) -> Bool {
        plansAnswered || setup.states[item] == .met
    }

    @ViewBuilder private func key(_ account: String, _ label: String) -> some View {
        if let url = ProviderChoices.keyURL(for: account) {
            Link("Create a key", destination: url)
        }
        if let note = ProviderChoices.planNote(for: account) {
            Text(note).font(.callout).foregroundStyle(.secondary)
        }
        FilmKeyField(session: session, account: account, label: label, transport: transport) {
            revision += 1
            // Keep RunPod open, because the next step is adding money there.
            if account != "runpod" {
                let gated = session.filmSetup(for: route).modelGate == .gated
                expanded = account == session.gpu.renderTokenKey && gated ? .modelAccess : nil
            }
        }.id(account)
    }
}

extension FilmSetup.Requirement {
    var title: String {
        switch self {
        case .runPod: "RunPod · Render and build RefPacks"
        case .readToken: "Hugging Face · Give the worker read access"
        case .modelAccess: "Access to the render model"
        case .publishing: "Hugging Face · Sign in for your own files"
        case .prompt: "Write prompts with AI"
        case .picture: "Make and edit pictures"
        }
    }
}

/// The second approval. It opens models that ask for an account, and nothing else.
private struct ModelReadingApproval: View {
    let session: StudioSession

    var body: some View {
        let reader = session.modelReader
        Text("This model’s owner asks who downloads it. Approve a second Hugging Face sign-in that can only read. "
            + "The worker gets it through your RunPod account. It can’t open your private files or change anything.")
        HStack {
            Button(reader.isConnected ? "Approve again" : "Approve read access") {
                Task { await session.approveModelReading() }
            }.disabled(reader.isBusy || session.busy || session.demoMode)
            if reader.isBusy {
                ProgressView().controlSize(.small)
                Button("Cancel") { reader.cancel() }
            } else if reader.isConnected {
                Button("Remove from this Mac") { Task { await session.removeModelReading() } }
                    .disabled(session.busy || session.demoMode)
            }
            Link("Sign up for Hugging Face", destination: HuggingFaceAuthorization.signUpURL)
        }
        if let error = reader.errorMessage {
            FailureNotice(error)
        } else if !reader.message.isEmpty {
            Text(reader.message).foregroundStyle(.secondary)
        }
    }
}

private struct PastedReadToken: View {
    let session: StudioSession
    let removed: () -> Void
    @State private var error: String?

    var body: some View {
        Text("Studio uses the read token you pasted for every render. Remove it to use your sign-ins instead.")
        Button("Remove pasted token") {
            do {
                try session.removePastedReadToken()
                removed()
            } catch { self.error = StudioSession.describe(error) }
        }.disabled(session.busy || session.demoMode)
        if let error { FailureNotice(error) }
    }
}

private extension FilmSetup.State {
    var label: String {
        switch self {
        case .missing: "Set up"
        case .checking: "Checking…"
        case .met: "Connected"
        case .unknown: "Check access"
        }
    }
}

private struct FilmKeyField: View {
    let session: StudioSession
    let account: String
    let label: String
    let transport: any HTTPTransport
    let saved: () -> Void
    @State private var server = ""
    @State private var value = ""
    @State private var checking = false
    @State private var error: String?

    var body: some View {
        let custom = account == "vllm"
        if custom {
            TextField("Custom server URL", text: $server)
                .onAppear { server = session.customBaseURL }
                .disabled(checking)
        }
        HStack {
            SecureField(custom ? "API key (optional)" : label, text: $value)
            Button(checking ? "Checking…" : "Check and save") { checking = true }
                .disabled((custom ? server : value).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .disabled(checking || session.demoMode || session.busy ||
            (account == "runpod" && session.hasStoppableCloudWork))
        .task(id: checking) {
            guard checking else { return }
            defer { checking = false }
            do {
                try await session.saveFilmKey(
                    value, account: account, server: custom ? server : nil, transport: transport
                )
                value = ""
                error = nil
                saved()
            } catch is CancellationError {
                return
            } catch { self.error = StudioSession.describe(error) }
        }
        if let error { FailureNotice(error) }
    }
}
