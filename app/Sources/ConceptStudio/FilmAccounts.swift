import ConceptCore
import Foundation
import Observation

/// One set of account checks for Welcome and the editors. Only the Keychain stores the keys.
/// A successful setup check never substitutes for the final paid-job preflight.
@MainActor @Observable
final class FilmAccounts {
    private var checks: [ServerlessRenderRoute: FilmSetup] = [:]
    @ObservationIgnored private var running: [ServerlessRenderRoute: Task<Void, Never>] = [:]
    private(set) var account = ""
    private(set) var tokenID = ""
    private var picture: FilmSetup.State = .missing

    func setup(for route: ServerlessRenderRoute) -> FilmSetup {
        var setup = checks[route] ?? FilmSetup()
        setup.states[.picture] = picture
        return setup
    }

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
            picture = available.isEmpty ? .missing : .met
        } catch {
            picture = .unknown(StudioSession.describe(error))
        }
    }

    func refresh(
        _ session: StudioSession, route: ServerlessRenderRoute,
        transport: any HTTPTransport = URLSessionTransport(timeout: 15), recheck: Bool = false,
        h3ImagePin: ServerlessRenderRoute.H3ImageServerlessPin? = ServerlessRenderRoute.currentH3ImagePin
    ) async {
        guard !session.demoMode, !Task.isCancelled else { return }
        if session.gpu.provider == nil { session.configureGPU() }
        let provider = session.gpu.provider as? RunPodProvider
        let fingerprint = session.gpu.runpodKeyFingerprint
        let token: String
        var initial = FilmSetup()
        do {
            token = try provider == nil ? "" : (session.secrets.read(session.gpu.renderTokenKey) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            initial.states[.readToken] = token.isEmpty ? .missing : .checking
        } catch {
            token = ""
            initial.states[.readToken] = .unknown(StudioSession.describe(error))
        }
        let id = SavedPod.fingerprint(token)
        if account != fingerprint || tokenID != id {
            running.values.forEach { $0.cancel() }
            running.removeAll()
            checks.removeAll()
            account = fingerprint
            tokenID = id
        }
        readLocalKeys(session)
        // The session owns the check. Closing one sheet must not cancel another window's result.
        if let current = running[route] {
            // A provider may have granted access since this request started.
            if !recheck { return await current.value }
            current.cancel()
        }
        initial.states[.runPod] = provider == nil ? .missing : .checking
        initial.states[.modelAccess] = token.isEmpty ? .unknown("Check with your read token.") : .checking
        checks[route] = initial
        let task = Task {
            defer { if !Task.isCancelled { running[route] = nil } }
            await check(
                session, route: route, provider: provider, token: token,
                transport: transport, h3ImagePin: h3ImagePin
            )
        }
        running[route] = task
        await task.value
    }

    private func check(
        _ session: StudioSession, route: ServerlessRenderRoute, provider: RunPodProvider?, token: String,
        transport: any HTTPTransport, h3ImagePin: ServerlessRenderRoute.H3ImageServerlessPin?
    ) async {
        func valid() -> Bool {
            !session.demoMode && !Task.isCancelled && account == session.gpu.runpodKeyFingerprint
        }
        guard valid() else { return }
        if let provider {
            do {
                try await ProviderCredentialValidator.checkRunPod(key: provider.key, transport: transport)
                guard valid() else { return }
                checks[route]?.states[.runPod] = .met
            } catch {
                guard valid() else { return }
                checks[route]?.states[.runPod] = .unknown(error.localizedDescription)
            }
        }
        guard valid(), !token.isEmpty else { return }
        let hub = RenderHub(token: token, transport: transport)
        do {
            try await hub.checkReadToken()
            guard valid() else { return }
            checks[route]?.states[.readToken] = .met
            try await hub.checkModel(route, h3ImagePin: h3ImagePin)
            guard valid() else { return }
            checks[route]?.states[.modelAccess] = .met
        } catch {
            guard valid() else { return }
            if checks[route]?.states[.readToken] == .checking {
                checks[route]?.states[.readToken] = .unknown(StudioSession.describe(error))
                checks[route]?.states[.modelAccess] = .unknown("Check with a valid read token.")
            } else {
                checks[route]?.states[.modelAccess] = .unknown(StudioSession.describe(error))
            }
        }
    }
}

extension StudioSession {
    func loadFilmConnections(_ operation: FilmSetup.Operation, all: Bool = false) async {
        guard !demoMode else { return }
        let requirements = FilmSetup().requirements(for: operation)
        if all || (requirements.contains(.prompt) && promptKeyAccount == "chatgpt") {
            await chatGPT.load()
        }
        if all, !demoMode, !Task.isCancelled { await openRouter.load() }
        if !demoMode, !Task.isCancelled, all || requirements.contains(.publishing) {
            _ = try? await huggingFace.loadPublishingProfile()
        }
    }

    var promptKeyAccount: String {
        let kind = promptModelRoute.kind
        return kind.hasPrefix("gateway/") ? "gateway" : kind
    }

    func filmSetup(for route: ServerlessRenderRoute) -> FilmSetup {
        var setup = filmAccounts.setup(for: route)
        if demoMode { return FilmSetup() }
        if filmAccounts.account != gpu.runpodKeyFingerprint { setup = FilmSetup() }
        if !(gpu.provider is RunPodProvider) { setup.states[.runPod] = .missing }
        setup.states[.publishing] = huggingFace.isBusy ? .checking :
            (huggingFace.isConnected && huggingFace.username != nil ? .met : .missing)
        if promptModelRoute.kind == "chatgpt" {
            setup.states[.prompt] = chatGPTReady && hasPromptModel ? .met : .missing
        } else {
            let connected = promptKeyAccount == "vllm"
                ? !customBaseURL.isEmpty && customBaseURL == preferences.string(forKey: "vllmBaseURL")
                : filmAccounts.promptKey == promptKeyAccount
            setup.states[.prompt] = hasPromptModel && connected ? .met : .missing
        }
        return setup
    }
}

extension StudioSession {
    func saveFilmKey(
        _ text: String, account: String, server: String? = nil,
        transport: any HTTPTransport = URLSessionTransport(timeout: 15)
    ) async throws {
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !demoMode, !key.isEmpty || account == "vllm", !busy else { throw CancellationError() }
        let original = try secrets.read(account)
        let previousURL = customBaseURL
        let target = (server ?? previousURL).trimmingCharacters(in: .whitespacesAndNewlines)
        if account == "vllm", key.isEmpty, let original, !original.isEmpty {
            throw StudioError.message("Re-enter your saved server key, or remove it in Settings first.")
        }
        let rendering = account == gpu.renderTokenKey
        if account == "runpod" {
            try await ProviderCredentialValidator.checkRunPod(key: key, transport: transport)
        } else if rendering {
            guard gpu.provider is RunPodProvider else { throw CancellationError() }
            try await RenderHub(token: key, transport: transport).checkReadToken()
        } else {
            let kind = account == "gateway" ? "gateway/anthropic" : account
            _ = try await ProviderModelCatalog.list(
                for: kind, apiKey: key, baseURL: target, trustedBaseURL: target,
                transport: transport.refusingRedirects()
            )
        }
        try Task.checkCancellation()
        guard !busy, !demoMode, try secrets.read(account) == original,
              !rendering || account == gpu.renderTokenKey, account != "runpod" || !hasStoppableCloudWork,
              account != "vllm" || previousURL == customBaseURL else {
            throw StudioError.message("Your account or running jobs changed. Check the connection again.")
        }
        if !key.isEmpty { try secrets.save(key, account: account) }
        clearProviderModelChoices(for: account == "gateway" ? "gateway/anthropic" : account)
        if account == "runpod" { configureGPU() }
        if account == "vllm" {
            customBaseURL = target
            preferences.set(target, forKey: "vllmBaseURL")
        }
        if account == "openrouter" { await openRouter.load() }
        providerCredentialRevision += 1
    }
}

extension StudioSession {
    func checkedRenderToken(for route: ServerlessRenderRoute) -> String? {
        guard !demoMode, filmAccounts.account == gpu.runpodKeyFingerprint,
              filmAccounts.setup(for: route).states[.modelAccess] == .met,
              let token = try? secrets.read(gpu.renderTokenKey)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty, SavedPod.fingerprint(token) == filmAccounts.tokenID else { return nil }
        return token
    }
}
