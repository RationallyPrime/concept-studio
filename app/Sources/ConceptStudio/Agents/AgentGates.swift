import ConceptCore
import Foundation

/// What a person has to answer before some jobs. An AI app can't answer for them. It gets the reason at once, and the
/// person gets the question Studio always asks.
@MainActor extension StudioSession {
    /// Shows `question` unless something else is on screen, and returns why the AI app's job did not start.
    private func putToDirector(_ reason: String, _ question: @escaping @MainActor () async -> Void) -> StudioError {
        let busy = Self.windowIsBusy
        if !busy { Task { await question() } }
        return .message(reason + (busy
                ? " They have a dialog open in ConceptStudio, so ask them to close it first."
                : " Studio is asking them now.")
            + " Nothing was started. Try again once they have answered.")
    }

    func requireAcceptedLicence(for route: ServerlessRenderRoute) throws {
        guard gpu.unacceptedLicence(for: route) != nil else { return }
        throw putToDirector("The director has to accept this model’s licence first.") { [gpu] in
            _ = await gpu.reviewLicence(for: route)
        }
    }

    func requireAcceptedLicence(for use: GPUWorkspace.ModelUse, model: ModelRow?) throws {
        guard gpu.unacceptedLicence(for: use, model: model) != nil else { return }
        throw putToDirector("The director has to accept this model’s licence first.") { [gpu] in
            _ = await gpu.reviewLicence(for: use, model: model)
        }
    }

    func requireRefPackEndpoint() throws {
        guard !gpu.mayUseRefPackEndpoint else { return }
        throw putToDirector("The director has to allow a build endpoint on their RunPod account first.") { [gpu] in
            _ = await gpu.reviewRefPackEndpoint()
        }
    }

    /// A build whose end nobody saw may still cost money.
    func requireNoInterruptedBuild() throws {
        guard let row = compute.interruptedBuild else { return }
        let reason = "An earlier RefPack build was interrupted, and the director has to check it first."
        throw putToDirector(reason) { [weak self] in _ = await self?.acknowledgeInterruptedBuild(row) }
    }

    /// For a job that can go on without the lab once the person has said no. A lab nobody signed in to is never
    /// reached, so there is nothing to ask.
    func requireAnswerAboutLabs(_ jobs: [ModelJob], film: ProductionProject) async throws {
        for job in jobs where filmSharing[film.id] == nil && model(for: job).account.isLab {
            guard await (try? resolvePromptEndpoint(for: job)) != nil else { continue }
            try requireAnswer(about: model(for: job).account, film: film)
        }
    }

    func requireAnswer(about account: ModelAccount, film: ProductionProject) throws {
        guard account.isLab, filmSharing[film.id] == nil else { return }
        throw putToDirector("Studio has to ask the director before this film goes to an AI lab.") { [weak self] in
            try? await self?.requireFilmMayGo(to: account, film: film)
        }
    }

    /// The same accounts the render review waits for, checked the same way. Returns the token the worker reads with.
    func requireAccounts(
        for route: ServerlessRenderRoute, operation: FilmSetup.Operation, privateInputs: Bool
    ) async throws -> String {
        await loadFilmConnections(operation)
        await filmAccounts.refresh(self, route: route, transport: filmAccounts.web)
        let missing = filmSetup(for: route).outstanding(for: operation).map(\.title)
        guard missing.isEmpty, let token = checkedRenderToken(for: route, privateInputs: privateInputs) else {
            throw missingAccounts(missing)
        }
        return token
    }

    func missingAccounts(_ missing: [String]) -> StudioError {
        let list = missing.isEmpty ? "your saved connections" : missing.formatted(.list(type: .and))
        errorMessage = "An AI app’s job can’t start until this is ready: \(list). Open Set up filmmaking to finish it."
        return .message(
            "The director has to finish setting up first: \(list). Studio shows them what is missing. "
                + "Nothing was started."
        )
    }
}

extension GPUWorkspace {
    func unacceptedLicence(for route: ServerlessRenderRoute) -> ModelRow.License? {
        unacceptedLicence(for: .renderRental, model: route.licensedModel.flatMap { modelTable.row(id: $0) })
    }
}
