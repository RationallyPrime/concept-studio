import Foundation

@MainActor
extension StudioSession {
    func connectOpenRouter() async {
        guard !demoMode, !busy else { return }
        let generation = chatGPTWorkGeneration
        guard await openRouter.connect(), generation == chatGPTWorkGeneration, !demoMode, !busy,
              !Task.isCancelled else { return }
        // A chosen account stays, so no job moves to paid credits by connecting.
        adoptAccount(.openrouter)
        rememberChoices()
        await openRouter.refresh()
        guard generation == chatGPTWorkGeneration, !demoMode, !busy, !Task.isCancelled else { return }
        _ = try? await refreshProviderModels(for: "openrouter")
        guard generation == chatGPTWorkGeneration, !demoMode, !busy, !Task.isCancelled else { return }
        message = openRouter.errorMessage == nil
            ? "OpenRouter connected. Choose its models under Models in Settings." : ""
    }
}
