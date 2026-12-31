import Foundation

@MainActor
extension StudioSession {
    func connectOpenRouter() async {
        guard !demoMode, !busy else { return }
        let generation = chatGPTWorkGeneration
        guard await openRouter.connect(), generation == chatGPTWorkGeneration, !demoMode, !busy,
              !Task.isCancelled else { return }
        usingPodCaptioner = false
        // A ChatGPT plan stays the main account, so no job moves from it to paid credits.
        if mainAccount != .chatgpt { mainAccount = .openrouter }
        rememberChoices()
        await openRouter.refresh()
        guard generation == chatGPTWorkGeneration, !demoMode, !busy, !Task.isCancelled else { return }
        _ = try? await refreshProviderModels(for: "openrouter")
        guard generation == chatGPTWorkGeneration, !demoMode, !busy, !Task.isCancelled else { return }
        message = openRouter.errorMessage == nil
            ? "OpenRouter connected. Choose its models under Models in Settings." : ""
    }
}
