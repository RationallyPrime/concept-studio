import ConceptCore
import Foundation

extension GPUWorkspace {
    /// Downloads one project-owned finished run; the current run and Hub status stay independent.
    func downloadRun(_ selected: TrainingRun) async {
        await perform {
            guard !self.demoMode else {
                throw StudioError.message("The demo has no trained weights. Save a model from a real training run.")
            }
            guard let project = self.projectFolder,
                  let index = self.runHistory.firstIndex(where: { $0.runID == selected.runID }) else {
                throw StudioError.message("Open this training run's original project before saving its model.")
            }
            let run = self.runHistory[index]
            guard run.hasFinishedModel else {
                throw StudioError.message("Finish this training run before saving its trained model.")
            }
            guard let agent = self.agent, self.hasRunningPod, !run.volumeID.isEmpty,
                  run.volumeID == self.currentVolumeID else {
                throw StudioError.message("Connect a cloud GPU to this run's saved storage, then save its model.")
            }
            let listed = try await agent.runFiles(runID: run.runID)
            let files = RunArtifacts.selection(listed)
            guard !files.isEmpty else {
                throw StudioError.message("No trained model was found for run \(run.runID).")
            }
            let folder = try self.resultsFolder(for: run.runID)
            let logs = try await self.saveTrainedModel(files, runID: run.runID, into: folder, agent: agent)
            let missed = try await self.saveEarlierCheckpoints(listed, runID: run.runID, into: folder, agent: agent)
            try Task.checkCancellation()
            guard self.projectFolder == project,
                  let current = self.runHistory.firstIndex(where: { $0.runID == run.runID }) else {
                throw StudioError.message("Open this run's original project to record its saved model.")
            }
            let previous = self.runHistory[current]
            self.runHistory[current].retrievedCheckpoint = files.first
            self.runHistory[current].localFolder = folder.path
            guard self.saveProjectRecord() else {
                self.runHistory[current] = previous
                throw StudioError.message(self.message)
            }
            self.message = "The selected run's trained model is saved to \(folder.path)." + Self.logsSentence(logs)
                + missed
        }
    }

    func retrievePendingResult() async throws {
        guard let result, result.state == .pending else {
            throw StudioError.message("There is no finished training result waiting to be saved.")
        }
        let destination = try computeJobs?.origin(ofTrainingRun: result.runID)
        let project = destination ?? projectFolder
        let scoped = destination?.startAccessingSecurityScopedResource() == true
        defer { if scoped { destination?.stopAccessingSecurityScopedResource() } }
        guard destination != nil || projectFolder == nil || projectOwnsRun(result.runID) else {
            throw StudioError.message("Open this training run's original project before retrieving its outputs.")
        }
        guard let agent, hasRunningPod, resultIsOnThisPod(result) else {
            throw StudioError.message(
                result.volumeID.hasPrefix("pod:")
                    ? "Start the original cloud GPU for run \(result.runID), then retrieve its outputs."
                    : "Rent a cloud GPU on the storage that holds run \(result.runID), then retrieve it."
            )
        }
        let revision = agentStartRevision
        if try await publishPendingResult(result, agent: agent) {
            try requireCurrentAgentStart(revision)
            guard self.result == result else { return }
            var pushed = result
            pushed.state = .pushed(repo: result.outputRepo)
            updateResult(pushed.state)
            message = "Your LoRA was published to \(result.outputRepo)."
            return
        }
        await cancelCheckpointDelivery()
        let listed = try await agent.runFiles(runID: result.runID)
        let files = RunArtifacts.selection(listed)
        let hasPendingCheckpoints = try await pendingCheckpointStatus(for: result, agent: agent)
        guard !files.isEmpty else {
            if hasPendingCheckpoints == true {
                message = "Checkpoint uploads to \(result.outputRepo) are pending. "
                    + "The checkpoints remain on the cloud GPU for the next attempt."
                return
            }
            throw StudioError.message("No trained model was found for run \(result.runID).")
        }
        guard destination != nil || projectFolder == project else {
            throw StudioError.message("Open this run's original project to save its trained model.")
        }
        try requireCurrentAgentStart(revision)
        let folder = try resultsFolder(for: result.runID, origin: project)
        let logs = try await saveTrainedModel(files, runID: result.runID, into: folder, agent: agent)
        let missed = try await saveEarlierCheckpoints(listed, runID: result.runID, into: folder, agent: agent)
        try Task.checkCancellation()
        try requireCurrentAgentStart(revision)
        guard destination != nil || projectFolder == project, self.result == result else {
            throw StudioError.message("Open this run's original project to record its saved model.")
        }
        var retrieved = result
        if hasPendingCheckpoints == false {
            retrieved.state = .saved(folder: folder.path)
            retrieved.localFolder = nil
        } else {
            retrieved.localFolder = folder.path
        }
        self.result = retrieved
        do { try saveDeliveredResult(retrieved, to: project, checkpoint: files.first) } catch {
            self.result = result
            captureRunProgress()
            throw error
        }
        syncComputeResult(retrieved)
        persist()
        persistResult()
        scheduleWatchdogSync()
        message = "Your LoRA was saved to \(folder.path)." + Self.logsSentence(logs) + missed
            + unpublishedSentence(result)
        if hasPendingCheckpoints == true {
            message += " Checkpoint uploads to \(result.outputRepo) are still pending."
        } else if hasPendingCheckpoints == nil {
            message += " The checkpoint upload status could not be checked. The run stays pending."
        }
    }

    private func pendingCheckpointStatus(for result: TrainingResult, agent: any PodAgent) async throws -> Bool? {
        guard result.destination == .hub else { return false }
        do {
            return try await agent.hasPendingCheckpoints(runID: result.runID)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // An unavailable cloud status must not block the verified local copy or release cloud custody.
            return nil
        }
    }

    private func publishPendingResult(_ result: TrainingResult, agent: any PodAgent) async throws -> Bool {
        guard result.destination == .hub, canPushToHub, !result.outputRepo.isEmpty else { return false }
        do {
            try await requireServices(["push-lora"], from: agent)
            message = "Publishing the LoRA to \(result.outputRepo)…"
            try await agent.start("push-lora", gpus: [], params: paramsWithFreshHubToken([
                "run_id": .string(result.runID), "repo_id": .string(result.outputRepo),
                "private": .bool(result.isPrivate ?? true),
            ], service: "push-lora", agent: agent))
            try await waitForService("push-lora", runID: result.runID)
            return true
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            message = "Publishing to \(result.outputRepo) failed; saving the LoRA to this Mac instead."
            return false
        }
    }

    private func saveTrainedModel(_ files: [RunFile], runID: String, into folder: URL, agent: any PodAgent)
        async throws -> Int? {
        for file in files {
            try Task.checkCancellation()
            message = "Saving \(file.path) to this Mac…"
            try await download(file, runID: runID, into: folder, agent: agent)
        }
        return try await saveRunLogs(runID: runID, into: folder, agent: agent)
    }
}
