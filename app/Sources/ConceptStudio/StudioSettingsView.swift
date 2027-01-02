import ConceptCore
import SwiftUI

private enum CaptioningAccountChoice: String, CaseIterable, Identifiable {
    case chatGPT
    case openRouter
    case apiKey

    var id: String {
        rawValue
    }

    var title: String {
        switch self {
        case .chatGPT: "ChatGPT plan"
        case .openRouter: "OpenRouter"
        case .apiKey: "API key"
        }
    }
}

struct StudioSettingsView: View {
    @Bindable var session: StudioSession
    @State private var captioningAccount: CaptioningAccountChoice = .chatGPT
    @State private var account = "openrouter"
    @State private var enteredKey = ""
    @State private var runPodKey = ""
    @State private var runPodKeyChange: RunPodKeyChange?
    @State private var diagnosticsToken = ""
    @State private var keyPresence: [String: Bool] = [:]
    @State private var keyStatusText: [String: String] = [:]
    @State private var checkingAccount: String?
    @State private var keyCheckGeneration = 0
    @State private var runPodEndpointRevision = 0
    @State private var keyCheckTask: Task<Void, Never>?
    @State private var preferencesNote = ""
    @State private var failure: String?
    @Environment(\.openWindow) private var openWindow

    private let gateways = ["openrouter", "vercel", "gateway"]
    private let manualProviders = [
        "openrouter", "vercel", "gateway", "anthropic", "google", "openai", "xai", "meta", "vllm",
    ]
    private let additionalAccounts = ["runpod"]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Accounts & settings").font(.title2.weight(.semibold))
                }
                Spacer()
                if session.demoMode {
                    DemoBadge()
                } else {
                    FilmSetupButton(session: session, onReturn: reloadKeyStatuses)
                }
                ScreenHelpButton(screen: .settings)
            }.padding(24)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: StudioStyle.contentSpacing) {
                    StudioTermsHelp(terms: [.provider, .apiKey, .keychain, .gateway, .tokens])
                        .id(SettingsAnchor.setup)
                    Toggle("Advanced user", isOn: $session.advancedUser)
                    Text(
                        "Reveals custom servers, detailed concept, captioning and training controls, "
                            + "and unverified recipes."
                    )
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
                    VStack(alignment: .leading, spacing: 6) {
                        Picker("Voice casting", selection: $session.voiceCastingAvailability) {
                            ForEach(VoiceCastingAvailability.allCases) { option in
                                Text(option.title).tag(option)
                            }
                        }
                        .pickerStyle(.segmented)
                        Text(session.voiceCastingAvailability.summary)
                            .font(.callout).foregroundStyle(StudioStyle.supportingText)
                    }
                    Divider()
                    AppUpdateSettings()
                    NotificationSettingsSection().id(SettingsAnchor.notifications)
                    TelemetrySettingsSection(telemetry: StudioTelemetry.shared)
                    Divider()
                    modelAccounts.id(SettingsAnchor.modelAccounts)
                    AIPlansDisclosure(preferences: session.preferences)
                    Divider()
                    ModelsSettingsSection(session: session, failure: $failure).id(SettingsAnchor.models)
                    Divider()
                    ShotPromptSettings(session: session, failure: $failure, choosesModel: false)
                    Divider()
                    publishingAndTrainingAccounts
                    Divider()
                    ConnectorSettings()
                    Divider()
                    if !session.advancedUser, !session.advancedAccountOverrides.isEmpty {
                        StudioNotice("Advanced settings still in force: "
                            + session.advancedAccountOverrides.joined(separator: "; ")
                            + ". Turn on Advanced user to edit them.")
                    }
                    if session.advancedUser {
                        DisclosureGroup("Advanced: custom servers and cloud GPU") {
                            advancedPreferences.padding(.top, 12)
                        }
                    }
                    Divider()
                    StudioSection(
                        title: "Offline demo",
                        subtitle: session.demoMode
                            ? "The demo is offline and uses prepared examples."
                            : "Explore the whole journey with prepared examples without an account or spending."
                    ) {
                        Button("Try the offline demo") {
                            // The discard prompt is attached to the studio window; bring it in front of Settings.
                            openWindow(id: "studio")
                            session.useDemo()
                        }
                        .disabled(session.busy || session.hasStoppableCloudWork || session.gpu.isBusy)
                        .help("Opens the example project with simulated services; no credentials or network are used.")
                    }
                }.padding(24)
            }
            .showsRequestedSetting()
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ComputeWindowFooter(session: session, context: "Settings") { openWindow(id: "studio") }
        }
        .tint(StudioStyle.accent)
        .frame(minWidth: 640, idealWidth: 720, minHeight: 560, idealHeight: 660)
        .background(StudioStyle.canvas)
        .onAppear { reloadKeyStatuses() }
        .task(id: session.demoMode) {
            guard !session.demoMode else { return }
            await session.chatGPT.load()
            if ModelJob.allCases.contains(where: { session.model(for: $0).account == .chatgpt }) {
                await session.loadShotPromptChatGPTModels()
            }
            if !session.demoMode, !Task.isCancelled { await session.openRouter.load() }
        }
        .chatGPTPlanNotice(session)
        .failureAlert($failure, title: "Something needs your attention")
        .onChange(of: captioningAccount) { _, _ in enteredKey = "" }
        .onChange(of: account) { _, _ in enteredKey = "" }
        .onChange(of: session.demoMode) { _, _ in
            cancelKeyCheck()
            session.chatGPT.cancelSignIn()
            session.openRouter.cancel()
            enteredKey = ""
            runPodKey = ""
            reloadKeyStatuses()
        }
        .onDisappear {
            cancelKeyCheck()
            session.chatGPT.cancelSignIn()
            session.openRouter.cancel()
        }
        .onChange(of: session.openRouter.isBusy) { _, busy in if !busy { reloadKeyStatuses() } }
        .onChange(of: session.openRouter.isConnected) { _, connected in
            if !connected { session.clearProviderModelChoices(for: "openrouter") }
        }
    }

    private var modelAccounts: some View {
        StudioSection(
            title: "Connect a model account",
            subtitle: "Connect your accounts here, then choose under Models what each one does."
        ) {
            Picker("Connection", selection: $captioningAccount) {
                ForEach(CaptioningAccountChoice.allCases) { choice in
                    Text(choice.title).tag(choice)
                }
            }
            .pickerStyle(.segmented)
            .disabled(session.demoMode || session.busy)

            switch captioningAccount {
            case .chatGPT:
                ChatGPTSettingsSection(session: session).padding(.top, 12)
            case .openRouter:
                OpenRouterSettingsSection(session: session).padding(.top, 12)
            case .apiKey:
                manualProviderKey.padding(.top, 12)
            }
        }
    }

    private var manualProviderKey: some View {
        VStack(alignment: .leading, spacing: 12) {
            Form {
                Picker("Account", selection: $account) {
                    Section("Gateways") {
                        ForEach(gateways, id: \.self) { Text(title($0)).tag($0) }
                    }
                    Section("Direct providers and custom servers") {
                        ForEach(manualProviders.dropFirst(gateways.count), id: \.self) {
                            Text(title($0)).tag($0)
                        }
                    }
                }
                .help("Choose the service this key opens; it does not choose a model or change billing routes.")
                SecureField("Account key", text: $enteredKey, prompt: Text("Paste account key"))
                    .help("Saved in this Mac’s Keychain. It is never written to the project.")
                LabeledContent("Status", value: keyStatus(account))
            }.formStyle(.columns)

            if let url = ProviderChoices.keyURL(for: account) {
                Link("Get a key from \(title(account))", destination: url).foregroundStyle(StudioStyle.accent)
                    .help("Opens the service’s key settings; it does not create a key or buy credits.")
            }
            if let note = ProviderChoices.planNote(for: account) {
                Text(note).font(.callout).foregroundStyle(StudioStyle.supportingText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 12) {
                Button(checkingAccount == account ? "Checking key…" : "Save and check key") {
                    saveManualKey()
                }
                .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                .disabled(session.demoMode || session.busy || session.openRouter.isBusy
                    || checkingAccount != nil
                    || enteredKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .help("Saves the key, then checks it with a read-only provider request that generates nothing.")

                Button("Remove saved key") { removeKey(account) }
                    .disabled(session.demoMode || session.busy || session.openRouter.isBusy
                        || checkingAccount != nil || keyPresence[account] != true)
                    .help("Removes this key from the Mac; it does not revoke it at the provider.")
            }
        }
    }

    private var publishingAndTrainingAccounts: some View {
        StudioSection(
            title: "Publishing and training accounts",
            subtitle: "Use these accounts to publish datasets and rent cloud GPUs."
        ) {
            HuggingFaceAccountView(session: session, showsManualToken: true).id(SettingsAnchor.huggingFace)

            Divider()

            LabeledContent("RunPod", value: keyStatus("runpod")).id(SettingsAnchor.runPod)
            if !session.demoMode {
                RunPodConnectView(session: session) {
                    keyStatusText["runpod"] = "Connected"
                    keyPresence["runpod"] = true
                    runPodEndpointRevision &+= 1
                }
            }
            Form {
                SecureField("Or paste a RunPod API key", text: $runPodKey, prompt: Text("Paste API key"))
                    .help("Saved in this Mac’s Keychain and used only for RunPod account actions.")
            }.formStyle(.columns)
            HStack(spacing: 16) {
                if session.gpu.hasProvider { RunPodSignUpLink() }
                Link("API key settings", destination: RunPodProvider.apiKeysURL)
                    .foregroundStyle(StudioStyle.accent)
                    .help("Opens RunPod’s settings page to create or copy an API key; this app creates nothing.")
            }
            HStack(spacing: 12) {
                Button(checkingAccount == "runpod" ? "Checking key…" : "Save and check key") {
                    changeRunPodKey(.save)
                }
                .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                .disabled(session.demoMode || session.busy || checkingAccount != nil
                    || runPodKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .help("Saves the key, then lists your cloud GPUs on RunPod; it creates and rents nothing.")
                Button("Remove saved key") { changeRunPodKey(.remove) }
                    .disabled(session.demoMode || session.busy || checkingAccount != nil
                        || keyPresence["runpod"] != true)
                    .help("Removes this key from the Mac; it does not revoke it at RunPod.")
            }
            .confirmationDialog(
                "Work is still running on RunPod",
                isPresented: Binding(get: { runPodKeyChange != nil }, set: { if !$0 { runPodKeyChange = nil } }),
                presenting: runPodKeyChange
            ) { change in
                Button(change == .save ? "Change the key anyway" : "Remove the key anyway", role: .destructive) {
                    apply(change)
                }
                Button("Keep the saved key", role: .cancel) {}
            } message: { _ in
                Text("Studio stops and collects that work with the saved key. With no key, or one for another "
                    + "account, it can't, and the work can keep billing.")
            }
            RefPackServerlessEndpointSection(session: session, refreshToken: runPodEndpointRevision) {
                failure = $0
            }
        }
    }

    private func keyStatus(_ name: String) -> String {
        if session.demoMode { return "Demo · no key used" }
        guard keyPresence[name] == true else { return "Not set" }
        return keyStatusText[name] ?? "Saved in Keychain · not checked in this app session"
    }

    private func title(_ kind: String) -> String {
        switch kind {
        case "gateway": "Pydantic AI Gateway"
        case "huggingface": "Hugging Face"
        case "runpod": "RunPod"
        default: ProviderChoices.title(kind)
        }
    }

    private func reloadKeyStatuses() {
        guard !session.demoMode else {
            keyPresence = [:]
            keyStatusText = [:]
            return
        }
        do {
            keyPresence["logfire"] = try session.secrets.read("logfire")?.isEmpty == false
            for name in manualProviders + additionalAccounts {
                let present = try session.secrets.read(name)?.isEmpty == false
                keyPresence[name] = present
                if !present {
                    keyStatusText[name] = "Not set"
                } else if keyStatusText[name] == nil || keyStatusText[name] == "Not set" {
                    keyStatusText[name] = "Saved in Keychain · not checked in this app session"
                }
            }
        } catch {
            failure = StudioSession.describe(error)
        }
    }

    private func saveManualKey() {
        saveKey(account, value: enteredKey)
        enteredKey = ""
    }

    private enum RunPodKeyChange { case save, remove }

    /// Asks rather than refuses: a revoked key must stay replaceable while work is running.
    private func changeRunPodKey(_ change: RunPodKeyChange) {
        if session.hasStoppableCloudWork { runPodKeyChange = change } else { apply(change) }
    }

    private func apply(_ change: RunPodKeyChange) {
        guard change == .save else { return removeKey("runpod") }
        saveKey("runpod", value: runPodKey)
        session.runPodSignIn.startOver()
        runPodKey = ""
    }

    private func saveKey(_ name: String, value: String) {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        do {
            try session.secrets.save(value, account: name)
            session.providerCredentialRevision &+= 1
            keyPresence[name] = true
            keyStatusText[name] = "Checking…"
            clearProviderModels(for: name)
            reloadGPUKeysIfNeeded(name)
            cancelKeyCheck()
            let generation = keyCheckGeneration
            checkingAccount = name
            keyCheckTask = Task { await checkKey(name, generation: generation) }
        } catch {
            failure = StudioSession.describe(error)
        }
    }

    private func removeKey(_ name: String) {
        do {
            try session.secrets.save("", account: name)
            cancelKeyCheck()
            session.providerCredentialRevision &+= 1
            keyPresence[name] = false
            keyStatusText[name] = "Not set"
            clearProviderModels(for: name)
            reloadGPUKeysIfNeeded(name)
            if name == "openrouter" { Task { await session.openRouter.load() } }
        } catch {
            failure = StudioSession.describe(error)
        }
    }

    private func reloadGPUKeysIfNeeded(_ name: String) {
        guard ["runpod", "logfire"].contains(name) else { return }
        session.configureGPU()
        session.gpuKeysLoadedFor = session.gpu
        runPodEndpointRevision &+= 1
    }

    private func clearProviderModels(for account: String) {
        session.clearProviderModelChoices(for: account == "gateway" ? "gateway/anthropic" : account)
    }

    private func cancelKeyCheck() {
        keyCheckGeneration &+= 1
        keyCheckTask?.cancel()
        keyCheckTask = nil
        checkingAccount = nil
    }

    @MainActor
    private func checkKey(_ name: String, generation: Int) async {
        defer {
            if generation == keyCheckGeneration {
                checkingAccount = nil
                keyCheckTask = nil
            }
        }
        do {
            switch name {
            case "runpod":
                let key = try session.secrets.read(name) ?? ""
                try await ProviderCredentialValidator.checkRunPod(key: key)
                try Task.checkCancellation()
                guard generation == keyCheckGeneration else { return }
                try? await session.gpu.rememberQueues()
                runPodEndpointRevision &+= 1
                keyStatusText[name] = "Works · account accepted the key"
            case "openrouter":
                await session.openRouter.refresh()
                try Task.checkCancellation()
                guard generation == keyCheckGeneration else { return }
                if let error = session.openRouter.errorMessage { throw StudioError.message(error) }
                let models = try await session.refreshProviderModels(for: name)
                guard generation == keyCheckGeneration else { return }
                keyStatusText[name] = "Works · \(models.count) models listed"
                session.adoptAccount(.openrouter)
            default:
                let kind = name == "gateway" ? "gateway/anthropic" : name
                let models = try await session.checkSavedProviderKey(for: kind)
                guard generation == keyCheckGeneration else { return }
                keyStatusText[name] = "Works · \(models.count) models listed"
                session.adoptAccount(ModelAccount(rawValue: kind))
            }
        } catch is CancellationError {
            if generation == keyCheckGeneration { keyStatusText[name] = "Saved in Keychain · check cancelled" }
        } catch {
            if generation == keyCheckGeneration {
                keyStatusText[name] = FailureExplanation.summary(StudioSession.describe(error))
            }
        }
    }
}

extension StudioSettingsView {
    private var advancedPreferences: some View {
        VStack(alignment: .leading, spacing: 12) {
            StudioTermsHelp(terms: [
                .vllm, .containerImage, .networkStorage, .podDisk, .sshPublicKey, .logfireDiagnostics, .provider,
            ])
            Form {
                TextField("vLLM server URL", text: $session.customBaseURL)
                    .help("An OpenAI-compatible server you control; the vLLM key goes only to this configured host.")
                TextField("Saved storage ID", text: $session.volumeID, prompt: Text("Optional"))
                    .help("An existing persistent storage volume (a RunPod network volume) in the data center "
                        + "used for a rental.")
                TextField(
                    "SSH public key",
                    text: $session.sshPublicKey,
                    prompt: Text("Optional · id_ed25519.pub"),
                    axis: .vertical
                )
                .lineLimit(2 ... 4)
                .help("Enables direct SSH and rsync on newly rented GPUs. Paste your public .pub key; "
                    + "the private key stays on this Mac. Leave blank to keep SSH off.")
                SecureField(
                    "Diagnostics token",
                    text: $diagnosticsToken,
                    prompt: Text(keyPresence["logfire"] == true ? "Saved in Keychain" : "Optional")
                )
                .help("A Logfire write token. Cloud GPUs rented while it is saved send their timings and states "
                    + "to that Logfire project: never images, clips or captions. Without one, nothing is sent.")
            }.formStyle(.columns)
            if keyPresence["logfire"] == true {
                Button("Stop sending diagnostics") { removeKey("logfire") }
                    .disabled(session.demoMode || session.busy)
                    .help("Removes the diagnostics token from the Mac. Cloud GPUs rented from now on send nothing.")
            }
            HStack(spacing: 12) {
                Button("Save preferences") {
                    session.rememberChoices()
                    saveDiagnosticsToken()
                    // A volume ID saved here is an explicit storage choice over an earlier "No saved storage".
                    if !session.volumeID.isEmpty { session.gpu.chooseStorage(session.volumeID) }
                    session.configureGPU()
                    session.gpuKeysLoadedFor = session.gpu
                    preferencesNote = "Preferences saved."
                }
                .disabled(session.demoMode)
                .help("Saves these Mac-level choices and configures cloud GPU controls; it rents nothing.")
                if !preferencesNote.isEmpty {
                    Label(preferencesNote, systemImage: "checkmark.circle").font(.callout)
                }
            }
        }
    }

    private func saveDiagnosticsToken() {
        let token = diagnosticsToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return }
        do {
            try session.secrets.save(token, account: "logfire")
            keyPresence["logfire"] = true
            diagnosticsToken = ""
        } catch {
            failure = StudioSession.describe(error)
        }
    }
}
