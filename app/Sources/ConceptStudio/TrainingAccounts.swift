import ConceptCore
import Foundation

extension FilmSetup.Requirement {
    var trainingTitle: String {
        switch self {
        case .runPod: "RunPod · Rent a training GPU"
        case .publishing: "Hugging Face · Training account"
        case .modelAccess: "Hugging Face · Unlock the training model"
        default: title
        }
    }
}

extension GPUWorkspace {
    var trainingOperation: FilmSetup.Operation {
        .training(gated: exactModelRow?.source.gated == true, publishedDataset: !usesLocalDataset)
    }

    var trainingAccountChecks: FilmSetup {
        var setup = FilmSetup()
        setup.states[.runPod] = provider is RunPodProvider ? .checking : .missing
        setup.states[.publishing] = hasHubCredential ? .checking : .missing
        setup.states[.modelAccess] = hasHubCredential ? .checking : .unknown("Connect your training account first.")
        return setup
    }

    /// Check the same account a Secure Cloud rental receives. Render-only tokens cannot satisfy this check.
    func checkTrainingAccounts(transport: any HTTPTransport) async -> FilmSetup {
        var setup = trainingAccountChecks
        guard !demoMode else { return FilmSetup() }
        if let runpod = provider as? RunPodProvider {
            do {
                try await ProviderCredentialValidator.checkRunPod(key: runpod.key, transport: transport)
                setup.states[.runPod] = .met
            } catch {
                setup.states[.runPod] = .unknown(StudioSession.describe(error))
            }
        }
        guard !Task.isCancelled, hasHubCredential else { return setup }
        let token: String
        do {
            token = try await freshHubToken()
            if !usesHubOAuth {
                try await ProviderCredentialValidator.checkHuggingFace(token: token, transport: transport)
            }
            setup.states[.publishing] = .met
        } catch {
            setup.states[.publishing] = .unknown(StudioSession.describe(error))
            setup.states[.modelAccess] = .unknown("Reconnect your training account first.")
            return setup
        }
        guard !Task.isCancelled, let model = exactModelRow, model.source.gated else { return setup }
        guard cloudGPUHoldsHubToken else {
            setup.states[.modelAccess] = .unknown("Select a Secure Cloud GPU with Hugging Face access for this model.")
            return setup
        }
        do {
            let url = URL(string: "https://huggingface.co/api/models")!
                .appendingPathComponent(model.modelRef).appendingPathComponent("auth-check")
            var request = URLRequest(url: url)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let response = try await transport.refusingRedirects().send(request)
            switch response.status {
            case 200 ..< 300: setup.states[.modelAccess] = .met
            case 401, 403, 404:
                setup.states[.modelAccess] = .unknown(
                    "Check access to \(model.displayName) with your training account (HTTP \(response.status))."
                )
            default: setup.states[.modelAccess] = .unknown("Could not verify model access. Try again.")
            }
        } catch {
            setup.states[.modelAccess] = .unknown(StudioSession.describe(error))
        }
        return setup
    }
}
