import ConceptCore
import SwiftUI

extension StudioSession {
    var promptModelUnavailableReason: String? {
        promptModelUnavailableReason(for: .writeShotPrompt)
    }

    /// A project's own server stands in only while Settings names none, and a rented caption server never does.
    private var promptServer: String {
        customBaseURL.isBlank && !usingPodCaptioner ? vllmTargetURL : customBaseURL
    }

    func promptModelUnavailableReason(for job: ModelJob) -> String? {
        if demoMode {
            return ShotPromptWriter.Failure.demoMode.localizedDescription
        }
        let choice = model(for: job)
        if choice.account == .chatgpt {
            if let account = chatGPT.selectedAccount, !account.isSignedIn || !account.hasPlanPermission {
                return "Sign in with ChatGPT in Settings and allow use of your plan, "
                    + "or choose another account under Models."
            }
            return nil
        }
        if choice.account == .ownServer, promptServer.isBlank {
            return usingPodCaptioner
                ? ShotPromptWriter.Failure.podCaptionerUnsupported.localizedDescription
                : "Enter a custom server URL in Settings, or choose another account under Models."
        }
        if choice.model.isEmpty {
            return "No model is chosen for \(ProviderChoices.title(choice.account)). "
                + "Choose one under Models in Settings."
        }
        return nil
    }

    var hasPromptModel: Bool {
        promptModelUnavailableReason == nil
    }

    static func describePromptError(_ error: any Error) -> String {
        ShotPromptWriter.redact(StudioSession.describe(error))
    }

    func promptEndpoint(
        for job: ModelJob,
        transport: any HTTPStreamingTransport = URLSessionTransport()
    ) async throws -> ResolvedEndpoint {
        if demoMode { throw ShotPromptWriter.Failure.demoMode }
        let choice = model(for: job)
        if choice.account == .chatgpt {
            return try await resolveChatGPTPromptEndpoint(for: job, transport: transport)
        }
        if choice.account == .ownServer, promptServer.isBlank, usingPodCaptioner {
            throw ShotPromptWriter.Failure.podCaptionerUnsupported
        }
        if let reason = promptModelUnavailableReason(for: job) {
            throw ShotPromptWriter.Failure.unconfigured(reason)
        }
        try Task.checkCancellation()
        return try endpoint(
            model: choice.model,
            kind: choice.kind,
            account: choice.account,
            settings: [:],
            thinking: choice.thinking,
            baseURL: promptServer,
            transport: transport,
            forShotPrompt: true
        )
    }

    private func resolveChatGPTPromptEndpoint(
        for job: ModelJob,
        transport: any HTTPStreamingTransport
    ) async throws -> ResolvedEndpoint {
        await loadShotPromptChatGPTModels()
        try Task.checkCancellation()
        guard let account = chatGPT.selectedAccount, account.isSignedIn, account.hasPlanPermission else {
            throw ShotPromptWriter.Failure.unconfigured(
                "Sign in with ChatGPT in Settings and allow use of your plan, "
                    + "or choose another account under Models."
            )
        }
        // Read after the plan's models are listed, so our pick is one it includes.
        let choice = model(for: job)
        let chosen = choice.model
        let refreshError = chatGPT.errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !chosen.isEmpty else {
            if let refreshError, !refreshError.isEmpty {
                throw ShotPromptWriter.Failure.failed(
                    "Could not load ChatGPT models: \(ShotPromptWriter.redact(refreshError))"
                )
            }
            throw ShotPromptWriter.Failure.unconfigured(
                "No ChatGPT model is available for this account. "
                    + "Refresh the models under Models in Settings or choose another account."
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
                    + "Choose an available model under Models in Settings."
            )
        }
        let requestSettings = try RequestSettings(settings: [:], thinking: choice.thinking)
        try ChatGPTModelClient.validate(settings: requestSettings, outputMode: .native)
        return ResolvedEndpoint(
            client: ChatGPTModelClient(
                model: chosen,
                accessToken: chatGPT.tokenProvider(accountID: account.id),
                clipStills: ClipFrameSheet.stills,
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
            endpoint: { try await self.promptEndpoint(for: .nameTake, transport: transport) },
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
                input, using: endpoint ?? { try await self.promptEndpoint(for: .writeShotPrompt) },
                waitForDeadline: waitForDeadline
            )
        }
    }
}

/// The shot prompt switch and its model, on Settings' own screen and in film setup.
struct ShotPromptSettings: View {
    @Bindable var session: StudioSession
    @Binding var failure: String?
    /// Settings lists the model with every other job, so only film setup shows it here.
    var choosesModel = true

    var body: some View {
        StudioSection(
            title: "Shot prompts",
            subtitle: "Before a shot renders, a model can rewrite it in the H3 prompt format. "
                + "Long takes always use one to write each part."
        ) {
            Toggle("Rewrite short shot prompts", isOn: $session.rewriteShortShotPrompts)
                .toggleStyle(.switch)
            if choosesModel {
                ModelJobRow(session: session, job: .writeShotPrompt, failure: $failure)
            }
        }
        .disabled(session.demoMode)
    }
}
