import ConceptCore
import SwiftUI

extension StudioSession {
    func promptEndpoint() async throws -> ResolvedEndpoint {
        let followsCaptioning = shotPromptProvider.isEmpty
        let kind = followsCaptioning
            ? (endpointKind == "openai" && openAIUsesChatGPT ? "chatgpt" : endpointKind)
            : shotPromptProvider
        if followsCaptioning, kind == "vllm", usingPodCaptioner { throw ShotPromptWriter.Failure.unavailable }
        let model = followsCaptioning ? modelName : shotPromptModel
        if kind == "chatgpt" { await loadShotPromptChatGPTModels() }
        try Task.checkCancellation()
        return try endpoint(
            model: model,
            kind: kind,
            settings: [:],
            thinking: ThinkingLevel.none,
            baseURL: followsCaptioning ? vllmTargetURL : customBaseURL,
            forShotPrompt: true
        )
    }

    func loadShotPromptChatGPTModels() async {
        guard !demoMode, !Task.isCancelled else { return }
        if chatGPT.selectedAccount == nil { await chatGPT.load() }
        if chatGPTReady, chatGPT.availableModels.isEmpty, !Task.isCancelled { await chatGPT.refreshModels() }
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
