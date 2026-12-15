import ConceptCore
import SwiftUI

extension StudioSession {
    enum PromptModelRoute: Equatable {
        case followCaptioning(kind: String, model: String)
        case explicit(kind: String, model: String)

        var followsCaptioning: Bool {
            if case .followCaptioning = self { return true }
            return false
        }

        var kind: String {
            switch self {
            case let .followCaptioning(kind, _), let .explicit(kind, _): kind
            }
        }

        var model: String {
            switch self {
            case let .followCaptioning(_, model), let .explicit(_, model): model
            }
        }
    }

    var promptModelRoute: PromptModelRoute {
        let chosenProvider = shotPromptProvider.trimmingCharacters(in: .whitespacesAndNewlines)
        if chosenProvider.isEmpty {
            let captionKind = endpointKind.trimmingCharacters(in: .whitespacesAndNewlines)
            let kind = captionKind == "openai" && openAIUsesChatGPT ? "chatgpt" : captionKind
            return .followCaptioning(kind: kind, model: modelName.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return .explicit(
            kind: chosenProvider,
            model: shotPromptModel.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    var promptModelUnavailableReason: String? {
        if demoMode {
            return ShotPromptWriter.Failure.demoMode.localizedDescription
        }
        switch promptModelRoute {
        case let .followCaptioning(kind, model):
            if kind == "vllm", usingPodCaptioner {
                return ShotPromptWriter.Failure.podCaptionerUnsupported.localizedDescription
            }
            if kind.isEmpty {
                return "No Prompt model is configured. Choose a Prompt model in Settings."
            }
            if model.isEmpty {
                return "No captioning model is chosen. Choose a Prompt model in Settings or pick a captioning model."
            }
            if kind == "chatgpt", let account = chatGPT.selectedAccount,
               !account.isSignedIn || !account.hasPlanPermission {
                return "Sign in with ChatGPT in Settings and allow use of your plan, or choose another Prompt model."
            }
            if kind == "vllm", vllmTargetURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "Enter a custom server URL in Settings, or choose another Prompt model."
            }
            return nil
        case let .explicit(kind, model):
            if kind == "chatgpt" {
                if let account = chatGPT.selectedAccount, !account.isSignedIn || !account.hasPlanPermission {
                    return "Sign in with ChatGPT in Settings and allow use of your plan, "
                        + "or choose another Prompt model."
                }
                return nil
            }
            if model.isEmpty {
                return "No model is chosen for \(ProviderChoices.title(kind)). "
                    + "Choose a model under Prompt model in Settings."
            }
            if kind == "vllm", customBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "Enter a custom server URL in Settings, or choose another Prompt model."
            }
            return nil
        }
    }

    var hasPromptModel: Bool {
        promptModelUnavailableReason == nil
    }

    static func describePromptError(_ error: any Error) -> String {
        ShotPromptWriter.redact(StudioSession.describe(error))
    }

    func promptEndpoint() async throws -> ResolvedEndpoint {
        try await resolvePromptEndpoint(transport: URLSessionTransport())
    }

    func resolvePromptEndpoint(
        transport: any HTTPStreamingTransport = URLSessionTransport()
    ) async throws -> ResolvedEndpoint {
        if demoMode { throw ShotPromptWriter.Failure.demoMode }
        switch promptModelRoute {
        case let .followCaptioning(kind, model):
            if kind == "vllm", usingPodCaptioner {
                throw ShotPromptWriter.Failure.podCaptionerUnsupported
            }
            guard !kind.isEmpty else {
                throw ShotPromptWriter.Failure.unconfigured(
                    "No Prompt model is configured. Choose a Prompt model in Settings."
                )
            }
            guard !model.isEmpty else {
                throw ShotPromptWriter.Failure.unconfigured(
                    "No captioning model is chosen. Choose a Prompt model in Settings or pick a captioning model."
                )
            }
            if kind == "chatgpt" {
                return try await resolveChatGPTPromptEndpoint(
                    requestedModel: model, fallbackToFirst: false, transport: transport
                )
            }
            if kind == "vllm", vllmTargetURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw ShotPromptWriter.Failure.unconfigured(
                    "Enter a custom server URL in Settings, or choose another Prompt model."
                )
            }
            try Task.checkCancellation()
            return try endpoint(
                model: model,
                kind: kind,
                settings: [:],
                thinking: ThinkingLevel.none,
                baseURL: vllmTargetURL,
                transport: transport,
                forShotPrompt: true
            )
        case let .explicit(kind, model):
            if kind == "chatgpt" {
                return try await resolveChatGPTPromptEndpoint(
                    requestedModel: model, fallbackToFirst: true, transport: transport
                )
            }
            guard !model.isEmpty else {
                throw ShotPromptWriter.Failure.unconfigured(
                    "No model is chosen for \(ProviderChoices.title(kind)). "
                        + "Choose a model under Prompt model in Settings."
                )
            }
            if kind == "vllm", customBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw ShotPromptWriter.Failure.unconfigured(
                    "Enter a custom server URL in Settings, or choose another Prompt model."
                )
            }
            try Task.checkCancellation()
            return try endpoint(
                model: model,
                kind: kind,
                settings: [:],
                thinking: ThinkingLevel.none,
                baseURL: customBaseURL,
                transport: transport,
                forShotPrompt: true
            )
        }
    }

    private func resolveChatGPTPromptEndpoint(
        requestedModel: String,
        fallbackToFirst: Bool,
        transport: any HTTPStreamingTransport
    ) async throws -> ResolvedEndpoint {
        await loadShotPromptChatGPTModels()
        try Task.checkCancellation()
        guard let account = chatGPT.selectedAccount, account.isSignedIn, account.hasPlanPermission else {
            throw ShotPromptWriter.Failure.unconfigured(
                "Sign in with ChatGPT in Settings and allow use of your plan, or choose another Prompt model."
            )
        }
        let chosen: String
        if fallbackToFirst {
            let refreshed = shotPromptModel.trimmingCharacters(in: .whitespacesAndNewlines)
            chosen = refreshed.isEmpty ? (chatGPT.availableModels.first?.slug ?? "") : refreshed
        } else {
            chosen = requestedModel
        }
        let refreshError = chatGPT.errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !chosen.isEmpty else {
            if let refreshError, !refreshError.isEmpty {
                throw ShotPromptWriter.Failure.failed(
                    "Could not load ChatGPT models: \(ShotPromptWriter.redact(refreshError))"
                )
            }
            throw ShotPromptWriter.Failure.unconfigured(
                "No ChatGPT model is available for this account. "
                    + "Refresh models under Prompt model in Settings or choose another provider."
            )
        }
        guard chatGPT.availableModels.contains(where: { $0.slug == chosen }) else {
            if let refreshError, !refreshError.isEmpty {
                throw ShotPromptWriter.Failure.failed(
                    "Could not load ChatGPT models: \(ShotPromptWriter.redact(refreshError))"
                )
            }
            throw ShotPromptWriter.Failure.unconfigured(
                "ChatGPT model “\(chosen)” is not available for this account. "
                    + "Choose an available model under Prompt model in Settings."
            )
        }
        let requestSettings = try RequestSettings(settings: [:], thinking: ThinkingLevel.none)
        try ChatGPTModelClient.validate(settings: requestSettings, outputMode: .native)
        return ResolvedEndpoint(
            client: ChatGPTModelClient(
                model: chosen,
                accessToken: chatGPT.tokenProvider(accountID: account.id),
                prepareVideo: { data, mediaType in
                    try await ChatGPTClipSheet.prepare(data: data, mediaType: mediaType).content
                },
                transport: transport
            ),
            settings: requestSettings,
            outputMode: .native,
            requested: chosen,
            concurrency: concurrency
        )
    }

    func loadShotPromptChatGPTModels() async {
        guard !demoMode, !Task.isCancelled else { return }
        if chatGPT.selectedAccount == nil { await chatGPT.load() }
        if chatGPTReady, chatGPT.availableModels.isEmpty, !Task.isCancelled { await chatGPT.refreshModels() }
    }

    func takeRunNamer(
        transport: any HTTPStreamingTransport = URLSessionTransport(),
        waitForDeadline: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void = { deadline in
            try await Task.sleep(until: deadline, clock: .continuous)
        }
    ) -> TakeRunNamer? {
        guard !demoMode else { return nil }
        return TakeRunNamer(
            endpoint: { try await self.resolvePromptEndpoint(transport: transport) },
            waitForDeadline: waitForDeadline
        )
    }

    func shotPromptWriter(
        for recipe: ShotRecipe,
        waitForDeadline: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void = { deadline in
            try await Task.sleep(until: deadline, clock: .continuous)
        },
        using endpoint: (@MainActor () async throws -> ResolvedEndpoint)? = nil
    ) -> ShotPromptWriter.Write? {
        guard rewriteShortShotPrompts || recipe == .longTake else { return nil }
        return { input in
            let previous = self.message
            self.message = "Writing shot prompts…"
            defer { self.message = previous }
            return try await ShotPromptWriter.write(
                input, using: endpoint ?? self.promptEndpoint, waitForDeadline: waitForDeadline
            )
        }
    }
}

struct ShotPromptSettings: View {
    @Bindable var session: StudioSession
    @Binding var failure: String?
    @State private var customModels: [ProviderModelChoice] = []
    @State private var refreshing = false

    var body: some View {
        let provider = session.shotPromptProvider
        StudioSection(
            title: "Shot prompts",
            subtitle: "Before a shot renders, this model can rewrite it in the H3 prompt format. "
                + "Long takes always use it to write one beat per window."
        ) {
            Toggle("Rewrite short shot prompts", isOn: $session.rewriteShortShotPrompts)
                .toggleStyle(.switch)
            Form {
                Picker("Prompt model", selection: $session.shotPromptProvider) {
                    Text("Same as captioning").tag("")
                    Text("ChatGPT plan").tag("chatgpt")
                    ForEach(ProviderChoices.kinds, id: \.self) { Text(ProviderChoices.title($0)).tag($0) }
                }
                if provider == "chatgpt" {
                    ChatGPTModelPicker(
                        title: "Model",
                        model: $session.shotPromptModel,
                        models: session.chatGPT.availableModels
                    )
                } else if !provider.isEmpty {
                    ProviderModelPicker(
                        title: "Model",
                        providerKind: provider,
                        model: $session.shotPromptModel,
                        choices: provider == "vllm" ? customModels :
                            session.providerModelChoices[session.providerModelCacheKey(for: provider)] ?? [],
                        isRefreshing: refreshing,
                        refresh: { Task { await refreshModels(for: provider) } }
                    )
                }
            }
            .formStyle(.columns)
        }
        .disabled(session.demoMode)
        .onChange(of: provider) { _, provider in
            session.shotPromptModel = provider == "chatgpt"
                ? session.chatGPT.availableModels.first?.slug ?? ""
                : session.defaultModel(for: provider)
        }
        .task(id: provider == "chatgpt" ? session.chatGPT.selectedAccountID ?? "" : nil) {
            if provider == "chatgpt" { await session.loadShotPromptChatGPTModels() }
        }
        .onChange(of: session.chatGPT.availableModels) { _, models in
            if provider == "chatgpt", session.shotPromptModel.isEmpty, let first = models.first {
                session.shotPromptModel = first.slug
            }
        }
    }

    private func refreshModels(for provider: String) async {
        refreshing = true
        defer { refreshing = false }
        do {
            let models = try await session.checkSavedProviderKey(for: provider)
            if provider == "vllm" { customModels = models }
        } catch is CancellationError {
            return
        } catch {
            failure = StudioSession.describe(error)
        }
    }
}
