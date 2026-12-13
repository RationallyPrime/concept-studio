import ConceptCore
import Foundation

extension GPUWorkspace {
    /// Repeating a waiting action in its origin uses its position in the mixed list.
    func beginComputeJob(
        _ kind: ComputeJob.Kind,
        in folder: URL?,
        remoteID: String,
        detail: String = "",
        request: ComputeJobRequest? = nil,
        runBudget: Double? = nil
    ) async throws -> UUID? {
        guard let computeJobs, !demoMode else { return nil }
        guard let folder else { throw StudioError.message("Open the original folder for this Compute job.") }
        let waiting = computeJobs.records.first {
            $0.kind == kind && $0.originPath == folder.standardizedFileURL.path && $0.state == .waiting
                && $0.detail == detail
        }
        if let approval = computeJobs.scheduledOn, approval.jobID != waiting?.id {
            throw CancellationError()
        }
        var job: ComputeJob = if let waiting { waiting } else if kind == .training {
            try computeJobs.planTraining(in: folder)
        } else { ComputeJob(kind: kind, origin: folder) }
        if let original = job.request, let request, original != request {
            throw StudioError
                .message("The queued inputs differ. Run the saved request from Compute, or remove it first.")
        }
        job.budget = job.budget ?? runBudget ?? self.runBudget
        job.request = request
        let needsSwap = kind == .training ? needsTrainingImageSwap : needsAgentImageSwap
        if job.inputDigests == nil, let request, !request.inputFiles.isEmpty,
           needsSwap || computeJobs.records
               .contains(where: { $0.state.occupiesGPU || $0.state == .waiting }) {
            job.inputDigests = try await request.inputDigests(in: folder)
        }
        job.detail = detail
        job.remoteID = job.remoteID ?? remoteID
        job = try computeJobs.enqueue(job, in: folder)
        if needsSwap, let compute {
            if computeJobs.scheduledOn != nil { throw ComputeJobWaiting() }

            if hasProvider, offers.isEmpty { await refreshOffers() }
            await compute.trainingStart(confirmSwapOnly: true)
            throw ComputeJobWaiting()
        }
        let baseline = estimatedPodCost
        let ceiling = min(saved?.budget ?? budget, baseline + (job.budget ?? self.runBudget))
        try computeJobs.dispatch(
            job.id,
            podID: hasRunningPod ? pod?.id : nil,
            ceiling: ceiling,
            spend: baseline
        )
        if hasProductionReceipt, let compute, let id = pod?.id {
            try await compute.prepareProductionService(jobID: job.id, podID: id, render: false)
        }
        return job.id
    }

    var nextTrainingID: String {
        computeJobs?.records.first { $0.kind == .training && $0.state == .waiting && $0.detail.isEmpty &&
            $0.originPath == projectFolder?.standardizedFileURL.path
        }?.remoteID
            ?? "concept-" + UUID().uuidString.prefix(12).lowercased()
    }

    func trainingInputsForCompute(
        run id: String,
        capture: (@MainActor () async throws -> LocalTrainingDataset)?
    ) async throws
        -> LocalTrainingDataset? {
        if !usesLocalDataset,
           let queued = computeJobs?.records.first(where: { $0.remoteID == id && $0.state == .waiting }),
           case let .training(_, _, _, digest, _) = queued.request, digest != nil {
            if let capture { return try await capture() }
            guard let folder = projectFolder
            else { throw StudioError.message("Restore the original training dataset.") }
            return try await LocalTrainingDataset.prepare(projectFolder: folder)
        }
        return try await currentLocalDataset(capture: capture)
    }

    func verifyTrainingOrigin(_ origin: URL?, revision: Int) throws {
        try requireCurrentAgentStart(revision)
        guard projectFolder == origin else { throw StudioError.message("The training project changed.") }
    }

    func admitComputeTraining(
        _ dataset: String,
        output: HubDestination,
        local: LocalTrainingDataset?,
        id: String
    ) async throws -> UUID? {
        try checkFittingInputs(local)
        guard computeJobs != nil else { return nil }
        let video = local?.containsVideo ?? trainingDatasetContainsVideo
        var settings = trainingParams(
            dataset: id,
            inputFacts: (profile, triggerWords, video),
            items: local?.itemCount ?? publishedRepeatItemCount ?? datasetItemCount
        )
        settings["dataset_revision"] = .string(datasetRevision)
        settings["trainer"] = .string(trainer)
        if let initialization = initialCheckpoint { settings["initial_checkpoint"] = .string(initialization.path) }
        let data = try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(
            with: JSONValue.object(settings).pythonDumpsData()
        ), options: [.sortedKeys])
        return try await beginComputeJob(
            .training,
            in: projectFolder,
            remoteID: id,
            request: .training(
                dataset: dataset,
                output: output,
                settings: data,
                inputDigest: local?.digest,
                budget: runBudget
            ),
            runBudget: runBudget
        )
    }

    var needsTrainingImageSwap: Bool {
        needsAgentImageSwap || (isProductionLease && !isH3Training)
    }

    var needsAgentImageSwap: Bool {
        compute?.rental.mayBeBilling == true && !hasRunningPod
    }

    func confirmAvailableComputeServices(_ services: [AgentService]) throws {
        if computeJobs != nil,
           let service = services.first(where: { $0.hasGPUWork }) {
            throw StudioError
                .message("The pod is running " + service.name + ". Let it finish before starting this job.")
        }
    }

    func requireJobProtection(_ id: UUID?, remoteID: String) async throws {
        guard let id, let job = computeJobs?.records.first(where: { $0.id == id }) else { return }
        await scheduleWatchdogSync(.runAdmitted(.init(runID: remoteID, previousRunID: watchdogStatus?.runBudgetID)))?
            .value
        let protection = watchdogProtection
        let macEnforced = protection == .communityCloudMacEnforced && verifiedPodOnCurrentAccount
            && !podCloudConflict && podWatchdogPolicyMatches
        guard pod?.id == job.podID, protection == .cloudProtected || macEnforced,
              watchdogStatus?.runBudgetID == remoteID,
              let ceiling = job.ceiling, let applied = watchdogStatus?.budgetUSD,
              applied <= ceiling + 0.0001 else {
            throw StudioError.message("The pod has not confirmed the spending and idle protection for this job.")
        }
    }

    /// Keep an ambiguous POST in recovery. Only an explicit pre-spawn refusal may reopen this slot.
    func startComputeService(
        _ service: String, agent: any PodAgent, gpus: [Int], params: JSONObject, job id: UUID?,
        previousRun: TrainingRun? = nil
    ) async throws {
        let job = computeJobs?.records.first { $0.id == id }
        let revision = agentStartRevision
        try updateComputeJob(id, .unknown, detail: "Waiting for " + service + " to confirm.")
        do {
            try await agent.start(service, gpus: gpus, params: params)
        } catch let refusal as AgentStartRefused {
            try requireCurrentAgentStart(revision)
            guard isProductionLease, let computeJobs, let job, let podID = job.podID, podID == pod?.id,
                  computeJobs.records.first(where: { $0.id == id })?.state == .unknown else { throw refusal }
            try computeJobs.waitAfterPreparation(
                job.id, podID: podID, reason: refusal.reason, spend: observedProductionSpend(on: podID),
                refusedStartDetail: job.detail
            )
            if job.kind == .training, result?.runID == job.remoteID {
                // A resumed run keeps its already collected checkpoint and original run record.
                if let previousRun, let index = runHistory.firstIndex(where: { $0.runID == previousRun.runID }) {
                    runHistory[index] = previousRun
                    result = previousRun.result
                } else {
                    result?.state = .failed
                }
                trainingState = "Waiting to start"
                saveProjectRecord()
                persist()
                persistResult()
            }
            throw refusal
        }
    }

    func updateComputeJob(_ id: UUID?, _ state: ComputeJob.State, detail: String = "") throws {
        guard let id else { return }
        try computeJobs?.update(id, state: state, detail: detail, spend: estimatedPodCost)
    }

    func finishComputePreparation(_ id: UUID?) {
        guard let id, computeJobs?.records.first(where: { $0.id == id })?.state == .preparing else { return }
        do { try updateComputeJob(id, .failed, detail: "Preparation ended before submission.") } catch {
            failure = error.localizedDescription
        }
    }

    func syncComputeResult(_ result: TrainingResult) {
        do { try computeJobs?.settleTraining(result, podID: pod?.id, spend: estimatedPodCost) } catch {
            failure = error.localizedDescription
        }
    }

    /// Completion can arrive while another adapter (or the Launcher) is selected. In that case
    /// update only the originating run/result entries, preserving that folder’s other settings.
    func saveDeliveredResult(_ delivered: TrainingResult, to origin: URL?, checkpoint: RunFile? = nil) throws {
        guard let origin else { return }
        if origin.standardizedFileURL == projectFolder?.standardizedFileURL {
            let index = runHistory.firstIndex { $0.runID == delivered.runID }
            let previous = index.flatMap { runHistory[$0].retrievedCheckpoint }
            if let index, let checkpoint { runHistory[index].retrievedCheckpoint = checkpoint }
            guard saveProjectRecord() else {
                if let index { runHistory[index].retrievedCheckpoint = previous }
                throw StudioError.message(message)
            }
        } else {
            var record = ProjectTrainingRecord.load(from: origin)
            guard let index = record.runs.firstIndex(where: { $0.runID == delivered.runID })
            else { throw StudioError.message("The training record is missing from its original project.") }
            if let checkpoint { record.runs[index].retrievedCheckpoint = checkpoint }
            record.runs[index].result = delivered
            record.runs[index].localFolder = delivered.savedFolder
            if let active = saved?.run, active.runID == delivered.runID {
                record.runs[index].estimatedGPUCostUSD = active.estimatedGPUCostUSD
                record.runs[index].points = active.points
            }
            record.results.removeAll { $0.runID == delivered.runID }
            record.results.append(delivered)
            try record.save(to: origin)
        }
    }
}

struct ComputeJobWaiting: LocalizedError {
    var errorDescription: String? {
        "Job queued in Compute. Approve the compatible GPU before running it."
    }
}
