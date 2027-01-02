import ConceptCore
import Foundation

/// A training run on an AI app's budget: rents the GPU, waits for it, and presses Start training. The budget is
/// settled when RunPod confirms that the GPU has stopped, not when training ends.
@MainActor extension StudioSession {
    func trainingJob(_ work: AgentWork, film: ProductionProject, quoteOnly: Bool) async throws -> PreparedAgentJob {
        guard let set = project, !gpu.demoMode else {
            throw StudioError.message(
                "No training set is open. Ask the director to open the one to train on in ConceptStudio, beside "
                    + "the film."
            )
        }
        guard !gpu.needsTrainingModel else {
            throw StudioError.message("The director has to choose which model to train, on the Training screen.")
        }
        guard !gpu.hasRunningPod, !gpu.isBusy, !compute.rental.mayBeBilling, !compute.hasRecoveryWork else {
            throw StudioError.message(
                "A GPU is rented already, or Studio is still finding out about one. The director can see it in "
                    + "Compute. Nothing was started."
            )
        }
        if gpu.provider == nil { configureGPU() }
        guard gpu.provider != nil else { throw missingAccounts([FilmSetup.Requirement.runPod.title]) }
        await gpu.refreshOffers()
        let quotes = gpu.gpuChoices.compactMap { choice in
            gpu.trainingStopTime(on: choice.offer).map { (choice: choice, stop: $0) }
        }
        let wanted = work.gpu ?? gpu.selectedGPU
        guard let chosen = quotes.first(where: { $0.choice.id == wanted }) else {
            throw StudioError.message(
                quotes.isEmpty ? gpu.failure ?? "RunPod lists no GPU for this run now."
                    : "Choose a GPU by the name this gives: \(quotes.map(\.choice.id).joined(separator: ", "))."
            )
        }
        let job = AgentJob(
            id: UUID(), kind: .training, title: "Training \(set.directory.lastPathComponent)",
            most: MostItCanCost(rental: chosen.stop)
        )
        let needs = "At least \(gpu.requiredGPUMemoryGB) GB of GPU memory for \(gpu.effectiveModelRow.displayName)."
        if quoteOnly {
            return PreparedAgentJob(
                job: job, needs: needs, gpus: quotes.map { trainingGPU($0.choice, stop: $0.stop) }, run: { nil }
            )
        }
        if let reason = chosen.choice.unavailability { throw StudioError.message(reason.explanation + ".") }
        let missing = trainingPrerequisites.map(\.missing)
        guard missing.isEmpty, gpu.fittingTrainingIssue == nil else {
            throw StudioError.message(gpu.fittingTrainingIssue ?? "Before training, the director has to "
                + ModelTable.sentenceList(missing, conjunction: "and") + ". Nothing was started.")
        }
        try requireAcceptedLicence(for: .training, model: gpu.selectedLicenceRow)
        if gpu.usesRegularization { await prepareChatGPTModels() }
        // The slot is taken without the GPU, because Start training waits for work that uses it.
        return PreparedAgentJob(job: job) { [self] in
            try await train(job, on: chosen.choice, expecting: set.directory)
            return nil
        }
    }

    private func trainingGPU(_ choice: GPUChoice, stop: RentalStopTime) -> JobGPU {
        let estimate = gpu.nextRunEstimate(items: gpu.datasetItemCount, on: choice.offer)
        let timed = estimate?.measuredRange.map {
            "Runs like this took \($0.lowerBound.formatted(.number.precision(.fractionLength(0 ... 2)))) to "
                + "\($0.upperBound.formatted(.number.precision(.fractionLength(0 ... 2)))) seconds a step"
                + (gpu.effectiveModelRow.gpu.speed(clips: false)?.gpu.map { ", timed on \($0)." }
                    ?? ". Which GPU was not written down.")
        }
        return JobGPU(
            gpu: choice.id, memoryGB: choice.memory, usdPerHour: choice.hourlyPrice, stock: choice.stock.word,
            cannot: choice.unavailability?.explanation, secondsExpected: estimate.map { Int($0.expected) },
            speedNote: timed ?? JobGPU.unmeasured + " The time is a careful guess.", mostUSD: stop.mostUSD
        )
    }

    private func train(_ job: AgentJob, on choice: GPUChoice, expecting set: URL) async throws {
        let workspace = gpu, own = (run: gpu.runBudget, rental: gpu.budget, keepsRunning: gpu.keepsRunningWhenIdle)
        func restoreRentalSettings() {
            (workspace.budget, workspace.keepsRunningWhenIdle) = (own.rental, own.keepsRunning)
        }
        workspace.selectedGPU = choice.id
        workspace.rentsCaptionServer = false
        workspace.keepsRunningWhenIdle = false
        // The rental can never spend more than the budget holds back.
        (workspace.budget, workspace.runBudget, workspace.agentJob) = (job.most.dollars, job.most.dollars, job.id)
        defer { (workspace.runBudget, workspace.agentJob) = (own.run, nil) }
        guard workspace.quotedHourlyRate == choice.hourlyPrice else {
            restoreRentalSettings()
            throw StudioError.message("RunPod’s price changed. Ask again to see what it costs now.")
        }
        workspace.failure = nil
        await workspace.rent()
        guard workspace.hasRunningPod, workspace.saved?.agentJob == job.id else {
            restoreRentalSettings()
            throw StudioError.message(workspace.failure ?? compute.problem ?? "RunPod did not rent the GPU.")
        }
        do {
            try await waitForTrainingTools(on: workspace)
            guard project?.directory == set else {
                throw StudioError.message("The training set was closed before its run began.")
            }
            workspace.failure = nil
            await startTraining()
            guard workspace.isTraining else {
                throw StudioError.message(workspace.failure ?? errorMessage ?? "Training did not start.")
            }
        } catch {
            // Nobody is there to use a GPU whose run never began.
            await Task { await workspace.stopEverything(reason: .error) }.value
            throw StudioError.message(
                "Training did not start, so Studio stopped the GPU. " + Self.describe(error)
            )
        }
    }

    /// As long as the price already allows for renting, starting and uploading.
    private func waitForTrainingTools(on workspace: GPUWorkspace) async throws {
        let deadline = ContinuousClock.now + .seconds(TrainingTimeEstimate.startSeconds)
        while !canStartTraining {
            guard workspace === gpu, workspace.hasRunningPod else {
                throw StudioError.message("The GPU stopped before it was ready.")
            }
            guard ContinuousClock.now < deadline else {
                throw StudioError.message("The GPU was not ready after 20 minutes.")
            }
            try await Task.sleep(for: .seconds(2))
        }
    }
}
