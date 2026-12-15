import ConceptCore
import Foundation
import Observation

/// One set of account checks for Welcome and the editors. Only the Keychain stores the keys.
/// A successful setup check never substitutes for the final paid-job preflight.
@MainActor @Observable
final class FilmAccounts {
    private(set) var setup = FilmSetup()
    private var generation = 0
    private(set) var account = ""
    private(set) var route: H3VideoVariant?
    private(set) var tokenID = ""
    private(set) var promptKey: String?

    func readLocalKeys(_ session: StudioSession) {
        guard !session.demoMode else { return }
        let name = session.promptKeyAccount
        promptKey = nil
        if !name.isEmpty, name != "chatgpt", name != "vllm",
           let saved = try? session.secrets.read(name), !saved.isEmpty {
            promptKey = name
        }
        do {
            let available = try ImageModelClient(keys: session.keyStore).availableModels()
            setup.states[.picture] = available.isEmpty ? .missing : .met
        } catch {
            setup.states[.picture] = .unknown(StudioSession.describe(error))
        }
    }

    func refresh(
        _ session: StudioSession, route: H3VideoVariant,
        transport: any HTTPTransport = URLSessionTransport(timeout: 15)
    ) async {
        guard !session.demoMode else { return }
        generation += 1
        let current = generation
        if session.gpu.provider == nil { session.configureGPU() }
        account = session.gpu.runpodKeyFingerprint
        self.route = route
        setup = FilmSetup()
        readLocalKeys(session)
        tokenID = ""
        let provider = session.gpu.provider as? RunPodProvider
        setup.states[.runPod] = provider == nil ? .missing : .checking
        let token: String
        do {
            token = try provider == nil ? "" : (session.secrets.read(session.gpu.renderTokenKey) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            tokenID = SavedPod.fingerprint(token)
            setup.states[.readToken] = token.isEmpty ? .missing : .checking
            setup.states[.modelAccess] = token.isEmpty ? .unknown("Check with your read token.") : .checking
        } catch {
            token = ""
            setup.states[.readToken] = .unknown(StudioSession.describe(error))
        }
        func valid() -> Bool {
            generation == current && !session.demoMode && !Task.isCancelled
                && account == session.gpu.runpodKeyFingerprint
        }
        if let provider {
            do {
                try await ProviderCredentialValidator.checkRunPod(key: provider.key, transport: transport)
                guard valid() else { return }
                setup.states[.runPod] = .met
            } catch {
                guard valid() else { return }
                setup.states[.runPod] = .unknown(error.localizedDescription)
            }
        }
        guard valid(), !token.isEmpty else { return }
        let hub = RenderHub(token: token, transport: transport)
        do {
            try await hub.checkReadToken()
            guard valid() else { return }
            setup.states[.readToken] = .met
            try await hub.checkModel(route)
            guard valid() else { return }
            setup.states[.modelAccess] = .met
        } catch {
            guard valid() else { return }
            if setup.states[.readToken] == .checking {
                setup.states[.readToken] = .unknown(StudioSession.describe(error))
                setup.states[.modelAccess] = .unknown("Check with a valid read token.")
            } else {
                setup.states[.modelAccess] = .unknown(StudioSession.describe(error))
            }
        }
    }
}

extension StudioSession {
    var promptKeyAccount: String {
        let kind = promptModelRoute.kind
        return kind.hasPrefix("gateway/") ? "gateway" : kind
    }

    func filmSetup(for route: H3VideoVariant) -> FilmSetup {
        var setup = filmAccounts.setup
        if demoMode { return FilmSetup() }
        if filmAccounts.account != gpu.runpodKeyFingerprint { setup = FilmSetup() }
        if filmAccounts.route != route { setup.states[.modelAccess] = nil }
        if !(gpu.provider is RunPodProvider) { setup.states[.runPod] = .missing }
        setup.states[.publishing] = huggingFace.isBusy ? .checking :
            (huggingFace.isConnected && huggingFace.username != nil ? .met : .missing)
        if promptModelRoute.kind == "chatgpt" {
            setup.states[.prompt] = chatGPTReady && hasPromptModel ? .met : .missing
        } else {
            let connected = promptKeyAccount == "vllm" || filmAccounts.promptKey == promptKeyAccount
            setup.states[.prompt] = hasPromptModel && connected ? .met : .missing
        }
        return setup
    }
}

extension StudioSession {
    func saveFilmKey(
        _ text: String, account: String, transport: any HTTPTransport = URLSessionTransport(timeout: 15)
    ) async throws {
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !demoMode, !key.isEmpty, !busy else { throw CancellationError() }
        let original = try secrets.read(account)
        let target = customBaseURL
        let rendering = account == gpu.renderTokenKey
        if account == "runpod" {
            try await ProviderCredentialValidator.checkRunPod(key: key, transport: transport)
        } else if rendering {
            guard gpu.provider is RunPodProvider else { throw CancellationError() }
            try await RenderHub(token: key, transport: transport).checkReadToken()
        } else {
            let kind = account == "gateway" ? "gateway/anthropic" : account
            _ = try await ProviderModelCatalog.list(
                for: kind, apiKey: key, baseURL: customBaseURL, trustedBaseURL: customBaseURL, transport: transport
            )
        }
        try Task.checkCancellation()
        guard !busy, !demoMode, try secrets.read(account) == original,
              !rendering || account == gpu.renderTokenKey, account != "runpod" || !hasStoppableCloudWork,
              account != "vllm" || target == customBaseURL else {
            throw StudioError.message("Your account or running jobs changed. Check the connection again.")
        }
        try secrets.save(key, account: account)
        clearProviderModelChoices(for: account == "gateway" ? "gateway/anthropic" : account)
        if account == "runpod" { configureGPU() }
        if account == "vllm" { preferences.set(target, forKey: "vllmBaseURL") }
        providerCredentialRevision += 1
    }
}

extension StudioSession {
    func checkedRenderToken(for route: H3VideoVariant) -> String? {
        guard !demoMode, filmAccounts.route == route, filmAccounts.account == gpu.runpodKeyFingerprint,
              filmAccounts.setup.states[.modelAccess] == .met,
              let token = try? secrets.read(gpu.renderTokenKey)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty, SavedPod.fingerprint(token) == filmAccounts.tokenID else { return nil }
        return token
    }
}
