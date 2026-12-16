import ConceptCore
import SwiftUI

struct FilmSetupButton: View {
    let session: StudioSession
    var operation: FilmSetup.Operation = .take(publish: false, long: false)
    var route: ServerlessRenderRoute = .fl2va
    var label = "Set up filmmaking"
    var onReturn: () -> Void = {}
    var transport: any HTTPTransport = URLSessionTransport(timeout: 15)
    @State private var showing = false

    var body: some View {
        Button(label) { showing = true }
            .disabled(session.demoMode || session.busy)
            .sheet(isPresented: $showing, onDismiss: onReturn) {
                FilmSetupView(session: session, operation: operation, route: route, transport: transport)
            }
    }
}

struct FilmSetupView: View {
    @Bindable var session: StudioSession
    let operation: FilmSetup.Operation
    let route: ServerlessRenderRoute
    var transport: any HTTPTransport = URLSessionTransport(timeout: 15)
    @Environment(\.dismiss) private var dismiss
    @State private var expanded: FilmSetup.Requirement?
    @State private var revision = 0
    @State private var failure: String?
    @State private var imageProvider = "openai"

    var body: some View {
        let setup = session.filmSetup(for: route)
        let required = setup.requirements(for: operation)
        let remaining = setup.outstanding(for: operation)
        VStack(alignment: .leading, spacing: 14) {
            Text("Set up filmmaking").font(.title.bold())
            Text("Connect your own accounts. You can leave here at any time and return to the same setup.")
                .foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(heading).font(.headline)
                    ForEach(required, id: \.self) { row($0, setup: setup) }
                    if case .take = operation {
                        Text(Self.price).font(.callout).foregroundStyle(.secondary)
                    }
                    Text("When you need them").font(.headline).padding(.top, 10)
                    ForEach(FilmSetup.Requirement.allCases.filter { !required.contains($0) }, id: \.self) {
                        row($0, setup: setup)
                    }
                }.padding(3)
            }
            if let failure { Text(failure).foregroundStyle(.red).textSelection(.enabled) }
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
        .task { await session.loadFilmConnections(operation, all: true) }
        .onDisappear {
            session.chatGPT.cancelSignIn()
            session.openRouter.cancel()
        }
        .task(id: revision) {
            await session.filmAccounts.refresh(session, route: route, transport: transport, recheck: revision > 0)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            revision += 1
        }
        .onChange(of: session.demoMode) { if session.demoMode { dismiss() } }
        .chatGPTPlanNotice(session)
        .onChange(of: session.gpu.runpodKeyFingerprint) { revision += 1 }
        .onChange(of: session.providerCredentialRevision) { revision += 1 }
        .onChange(of: session.promptKeyAccount) { session.filmAccounts.readLocalKeys(session) }
        .onChange(of: session.openRouter.isConnected) { session.filmAccounts.readLocalKeys(session) }
    }

    private var heading: String {
        switch operation {
        case .take: "For your serverless take"
        case .refPack: "For your RefPack"
        case .prompt: "For writing prompts"
        case .picture: "For making pictures"
        }
    }

    static var price: String {
        let minutes = Int(H3VideoVariant.timeout / 60)
        return "Allow several minutes for a first take. Queue and startup times vary. "
            + "At up to \(StudioMoney.perHour(H3VideoVariant.maximumRate)), 5 minutes of execution cost up to "
            + "\(StudioMoney.format(H3VideoVariant.maximumRate / 12)). Execution stops after \(minutes) minutes. "
            + ComputePresentation.serverlessExtras
    }

    private func row(_ item: FilmSetup.Requirement, setup: FilmSetup) -> some View {
        let state = setup.states[item] ?? .missing
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                expanded = expanded == item ? nil : item
                failure = nil
            } label: {
                HStack {
                    Image(systemName: state == .met ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(state == .met ? Color.green : Color.secondary)
                    Text(item.title).fontWeight(.medium)
                    Spacer()
                    Text(state.label).foregroundStyle(.secondary)
                    Image(systemName: expanded == item ? "chevron.up" : "chevron.down")
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
                .accessibilityLabel(item.title)
                .accessibilityValue(state.label)
            if case let .unknown(reason) = state {
                Text(reason).font(.callout).foregroundStyle(.secondary)
            }
            if expanded == item { controls(item) }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder private func controls(_ item: FilmSetup.Requirement) -> some View {
        switch item {
        case .runPod:
            Text("RunPod supplies the GPU for takes and RefPacks. You pay RunPod directly. "
                + "We may earn a referral fee at no extra cost to you.")
            HStack {
                RunPodSignUpLink()
                Link("Create an API key", destination: RunPodProvider.apiKeysURL)
            }
            key("runpod", "RunPod API key")
        case .readToken:
            Text("Create a read-only Hugging Face token for the worker. It’s saved in Keychain for this RunPod "
                + "account and sent to RunPod as a secret when you render. Publishing uses a different sign-in.")
            HStack {
                Link("Sign up for Hugging Face", destination: HuggingFaceAuthorization.signUpURL)
                Link("Hugging Face tokens", destination: H3VideoVariant.tokenSettingsURL)
            }
            if session.gpu.provider is RunPodProvider {
                key(session.gpu.renderTokenKey, "Hugging Face read token")
            } else {
                Button("Connect RunPod first") { expanded = .runPod }
            }
        case .modelAccess:
            Text("Use the same Hugging Face account that created the read token. "
                + "Request access to the \(route.title) weights and return here to recheck.")
            Link("Render model access", destination: route.modelPageURL)
        case .publishing:
            Text("Only needed to publish local assets, including RefPacks for a serverless take.")
            HuggingFaceAccountView(session: session)
        case .prompt:
            Text("Use your own words for a short take. Long takes need a model to write each beat.")
            ShotPromptSettings(session: session, failure: $failure)
            if session.promptKeyAccount == "chatgpt" {
                ChatGPTSettingsSection(session: session)
            } else {
                if session.promptKeyAccount == "openrouter" {
                    OpenRouterSettingsSection(session: session)
                }
                key(session.promptKeyAccount, ProviderChoices.title(session.promptModelRoute.kind) + " API key")
            }
        case .picture:
            Text("Choose one API provider. ChatGPT plan sign-in covers text only.")
            Picker("Image provider", selection: $imageProvider) {
                Text("OpenAI").tag("openai")
                Text("Gemini").tag("google")
            }.pickerStyle(.segmented)
            key(imageProvider, "Image API key")
        }
    }

    @ViewBuilder private func key(_ account: String, _ label: String) -> some View {
        if let url = ProviderChoices.keyURL(for: account) {
            Link("Create a key", destination: url)
        }
        FilmKeyField(session: session, account: account, label: label, transport: transport) {
            revision += 1
            if account == "runpod", case .take = operation {
                expanded = .readToken
            } else {
                expanded = account == session.gpu.renderTokenKey ? .modelAccess : nil
            }
        }.id(account)
    }
}

extension FilmSetup.Requirement {
    var title: String {
        switch self {
        case .runPod: "RunPod · Render and build RefPacks"
        case .readToken: "Hugging Face · Give the worker read access"
        case .modelAccess: "Hugging Face · Unlock the render model"
        case .publishing: "Hugging Face · Publish local assets"
        case .prompt: "Write prompts with AI"
        case .picture: "Make and edit pictures"
        }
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
        if let error { Text(error).foregroundStyle(.red) }
    }
}
