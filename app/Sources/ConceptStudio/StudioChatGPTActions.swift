import ConceptCore
import Foundation

@MainActor
extension StudioSession {
    static let chatGPTUsageURL = URL(string: "https://chatgpt.com/settings/usage")!

    var usesChatGPTForThisRun: Bool {
        captionerAccount == .chatgpt || (useCritic && reviewerAccount == .chatgpt)
    }

    var chatGPTReady: Bool {
        guard let account = chatGPT.selectedAccount else { return false }
        return account.isSignedIn && account.hasPlanPermission && !chatGPT.isBusy
    }

    var chatGPTConfigurationIssue: String? {
        guard usesChatGPTForThisRun, !demoMode else { return nil }
        do {
            if captionerAccount == .chatgpt {
                try ChatGPTModelClient.validate(
                    settings: RequestSettings(
                        settings: project?.job.endpoints?.captioner.settings ?? [:], thinking: modelThinking
                    ), outputMode: outputMode
                )
            }
            if useCritic, reviewerAccount == .chatgpt {
                try ChatGPTModelClient.validate(
                    settings: RequestSettings(
                        settings: project?.job.endpoints?.critic?.settings ?? [:], thinking: criticThinking
                    ), outputMode: outputMode
                )
            }
            return nil
        } catch { return error.localizedDescription }
    }

    func useDefaultChatGPTSettings() {
        guard !busy, !demoMode else { return }
        if captionerAccount == .chatgpt { project?.job.endpoints?.captioner.settings = [:] }
        if useCritic, reviewerAccount == .chatgpt { project?.job.endpoints?.critic?.settings = [:] }
        outputMode = .native
        do {
            let job = try jobForCaptioning()
            project?.job = job
            saveProject()
        } catch { errorMessage = Self.describe(error) }
    }

    func connectChatGPT(accountID: String? = nil) async {
        guard !demoMode, !busy else { return }
        let generation = chatGPTWorkGeneration
        let account = chatGPT.accounts.first { $0.id == accountID }
        let enablePlan = account?.isSignedIn == true && account?.hasPlanPermission == false
        guard await chatGPT.signIn(accountID: accountID, enablePlanUsage: enablePlan),
              generation == chatGPTWorkGeneration, !demoMode, !busy, !Task.isCancelled,
              chatGPT.errorMessage == nil, chatGPT.selectedAccount?.hasPlanPermission == true,
              chatGPT.selectedAccount?.isSignedIn == true else { return }
        // Signing in moves nothing that already has an account, an OpenAI key's work included.
        adoptAccount(.chatgpt)
        openAIUsesChatGPT = openAIUsesChatGPT || usesPlanForOpenAI
        await chatGPT.refreshModels()
        guard generation == chatGPTWorkGeneration, !demoMode, !busy, !Task.isCancelled else { return }
        replaceModelsOutsidePlan()
        rememberChoices()
        showChatGPTPlanNotice = !preferences.bool(forKey: "chatGPTUsageAcknowledged")
    }

    /// Our pick was set before the plan listed its models, so it may name one the plan lacks.
    private func replaceModelsOutsidePlan() {
        let offered = Set(chatGPT.availableModels.map(\.slug))
        if captionerAccount == .chatgpt, !offered.contains(modelName) { startOnOurCaptionModel() }
        if reviewerAccount == .chatgpt, !offered.contains(criticModel) {
            criticModel = recommendedModel(for: .captionReview, on: .chatgpt)
        }
    }

    func acknowledgeChatGPTPlan() {
        preferences.set(true, forKey: "chatGPTUsageAcknowledged")
        showChatGPTPlanNotice = false
    }

    func stopForChatGPTUsageLimit(_ error: ChatGPTInferenceError) {
        chatGPTUsageLimitReached = true
        errorMessage = error.localizedDescription
        cancel()
    }

    func prepareChatGPTModels(duringConnectionTest: Bool = false) async {
        guard !demoMode, !busy || duringConnectionTest, !Task.isCancelled, usesChatGPTForThisRun else { return }
        let generation = chatGPTWorkGeneration
        await chatGPT.load()
        guard generation == chatGPTWorkGeneration, !demoMode, !busy || duringConnectionTest,
              !Task.isCancelled, usesChatGPTForThisRun,
              chatGPTReady, chatGPT.availableModels.isEmpty else { return }
        await chatGPT.refreshModels()
        // Until the plan's models are listed, ours is shown. The plan may not include it.
        if captionerAccount == .chatgpt, captionModel.source == .ours, project?.job.endpoints == nil {
            startOnOurCaptionModel()
        }
    }
}
