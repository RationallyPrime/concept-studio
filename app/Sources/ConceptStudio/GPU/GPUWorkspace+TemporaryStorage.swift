import ConceptCore
import Foundation
import ShotsMedia

extension RentedPod {
    /// Whether RunPod reports no disk that outlives a stop; nil when it reports no storage at all.
    var keepsNoFiles: Bool? {
        mounts.map { ($0.network ?? []).isEmpty && $0.persistent == nil }
    }
}

extension SavedPod {
    /// The disk this pod keeps while stopped.
    var keptDiskGB: Int {
        pod.mounts?.persistent?.size ?? RunPodProvider.podDiskGB
    }
}

/// A checkpoint that left the pod while its run was still training.
struct DeliveredCheckpoint: Codable, Equatable {
    let file: RunFile
    /// The Mac folder holding the verified copy; nil when the pod published it to the run's Hub repository.
    var folder: String?

    var label: String {
        RunArtifacts.checkpointStep(in: file.path).map { "step \($0)" }
            ?? (file.path as NSString).lastPathComponent
    }
}

extension RunArtifacts {
    static func usable(_ files: [RunFile]) -> [RunFile] {
        files.filter { file in
            let parts = file.path.split(separator: "/")
            return !parts.contains("..") && !file.path.hasPrefix("/")
                && !parts.contains("tensorboard") && !parts.contains("preprocessed")
        }
    }

    /// Checkpoints the person chose to keep.
    static func keptChecksums(_ files: [RunFile]) -> Set<String> {
        Set(files.filter { $0.path.hasPrefix("_kept/") }.map(\.sha256))
    }

    /// Every checkpoint once, newest first. A kept checkpoint repeats the bytes of the one it protects.
    static func checkpoints(_ files: [RunFile]) -> [RunFile] {
        var remaining = usable(files).filter { $0.path.hasSuffix(".safetensors") }
        var ordered: [RunFile] = []
        while let next = newest(remaining) {
            remaining.removeAll { $0.path == next.path }
            if !ordered.contains(where: { $0.sha256 == next.sha256 }) { ordered.append(next) }
        }
        return ordered
    }
}

extension GPUWorkspace {
    /// Nothing on this cloud GPU survives a stop, so finished work has to leave while it runs.
    var usesTemporaryStorage: Bool {
        saved?.temporaryStorage == true
    }

    /// Copies a finished run's earlier checkpoints, which a temporary cloud GPU cannot hand over later.
    /// The finished model is already saved, so a failure here is reported and never holds the GPU.
    func saveEarlierCheckpoints(_ listed: [RunFile], runID: String, into folder: URL, agent: any PodAgent)
        async throws -> String {
        guard usesTemporaryStorage else { return "" }
        let saved = Set(RunArtifacts.selection(listed).map(\.sha256))
        var missed = 0
        for file in RunArtifacts.checkpoints(listed) where !saved.contains(file.sha256) {
            try Task.checkCancellation()
            message = "Saving the earlier checkpoint \((file.path as NSString).lastPathComponent)…"
            do { _ = try await saveCheckpoint(file, runID: runID, into: folder, agent: agent) } catch {
                try Task.checkCancellation()
                missed += 1
            }
        }
        return missed == 0 ? "" : " \(missed) earlier checkpoint\(missed == 1 ? "" : "s") could not be copied and "
            + "will be deleted when the cloud GPU stops."
    }

    private var trainingOnTemporaryStorage: TrainingResult? {
        guard usesTemporaryStorage, hasRunningPod, let result, result.state == .training,
              resultIsOnThisPod(result) else { return nil }
        return result
    }

    func startCheckpointDelivery() {
        guard !demoMode, !isStopping, checkpointDeliveryTask == nil, trainingOnTemporaryStorage != nil,
              Date().timeIntervalSince(lastCheckpointCheck) >= checkpointCheckInterval else { return }
        Task { try? await deliverCheckpoints() }
    }

    /// Joins a delivery already under way; otherwise lists the run and delivers what is new.
    func deliverCheckpoints() async throws {
        if let checkpointDeliveryTask { return try await checkpointDeliveryTask.value }
        let work = Task {
            defer {
                self.checkpointDeliveryTask = nil
                self.lastCheckpointCheck = Date()
            }
            do {
                try await self.deliverNewCheckpoints()
                self.checkpointDeliveryFailure = nil
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                self.checkpointDeliveryFailure = error.localizedDescription
                throw error
            }
        }
        checkpointDeliveryTask = work
        try await work.value
    }

    func cancelCheckpointDelivery() async {
        checkpointDeliveryTask?.cancel()
        _ = try? await checkpointDeliveryTask?.value
    }

    private func deliverNewCheckpoints() async throws {
        guard let result = trainingOnTemporaryStorage, let agent else { return }
        let revision = agentStartRevision
        let files = try await agent.runFiles(runID: result.runID)
        let checkpoints = RunArtifacts.checkpoints(files)
        guard let newest = checkpoints.first else { return }
        let published = await publishedChecksums(for: result, listed: checkpoints)
        try requireCurrentAgentStart(revision)
        if let best = checkpoints.first(where: { published.contains($0.sha256) }) {
            recordDelivery(.init(file: best), runID: result.runID)
        }
        let missing = checkpoints.filter { !published.contains($0.sha256) }
        if result.destination == .hub {
            let kept = RunArtifacts.keptChecksums(files)
            undeliveredCheckpoint = missing.first { file in
                (file == newest || kept.contains(file.sha256)) && !deliveredCheckpoints.contains { path, checksum in
                    checksum == file.sha256 && path.hasSuffix("/\(result.runID)/\(file.path)")
                }
            }
            guard !missing.isEmpty else { return }
            let uploading = try await agent.hasPendingCheckpoints(runID: result.runID) == true
            try requireCurrentAgentStart(revision)
            // The pod is publishing these. Whatever it is not publishing is copied here instead.
            if uploading { return }
        }
        try await copyToMac(
            missing, of: result, listed: files, newestIsSafe: !missing.contains(newest),
            agent: agent, revision: revision
        )
    }

    /// The checksums the run's Hub repository holds. The pod saying it has nothing left to upload is not
    /// proof: it says the same about a checkpoint it could not stage.
    private func publishedChecksums(for result: TrainingResult, listed: [RunFile]) async -> Set<String> {
        guard result.destination == .hub, let repo = try? RepoID(result.outputRepo) else { return [] }
        // Kept per repository: the same weights in another repository prove nothing about this one.
        let known = publishedCheckpoints[repo.id] ?? []
        guard !listed.allSatisfy({ known.contains($0.sha256) }) else { return known }
        let hub = HubClient(tokenProvider: { [weak self] in try await self?.freshHubToken() }, transport: transport)
        guard let files = try? await hub.listFiles(repo: repo, revision: "main", kind: .model) else { return known }
        let published = known.union(files.filter(\.isLFS).map(\.oid))
        publishedCheckpoints[repo.id] = published
        return published
    }

    /// Copies checkpoints newest first. The newest finished one has to arrive, and so does any the person
    /// kept; the trainer prunes the other older ones while this runs.
    private func copyToMac(
        _ checkpoints: [RunFile], of result: TrainingResult, listed files: [RunFile], newestIsSafe: Bool,
        agent: any PodAgent, revision: Int
    ) async throws {
        let origin = try computeJobs?.origin(ofTrainingRun: result.runID)
        let scoped = origin?.startAccessingSecurityScopedResource() == true
        defer { if scoped { origin?.stopAccessingSecurityScopedResource() } }
        guard origin != nil || projectFolder == nil || projectOwnsRun(result.runID) else {
            undeliveredCheckpoint = checkpoints.first
            throw StudioError.message("Open this training run's original project to save its checkpoints.")
        }
        let folder = try resultsFolder(for: result.runID, origin: origin ?? projectFolder)
        let kept = RunArtifacts.keptChecksums(files)
        var copied = false, newestArrived = newestIsSafe
        for file in checkpoints {
            if deliveredCheckpoints[folder.path + "/" + file.path] == file.sha256 {
                newestArrived = true
                continue
            }
            if !newestArrived || kept.contains(file.sha256) { undeliveredCheckpoint = file }
            do {
                // A file still being written is no checkpoint yet, so the one before it has to arrive.
                guard try await saveCheckpoint(file, runID: result.runID, into: folder, agent: agent) else { continue }
            } catch {
                guard newestArrived, !kept.contains(file.sha256), !(error is CancellationError) else { throw error }
                continue
            }
            try requireCurrentAgentStart(revision)
            copied = true
            undeliveredCheckpoint = nil
            if !newestArrived {
                newestArrived = true
                recordDelivery(.init(file: file, folder: folder.path), runID: result.runID)
            }
        }
        undeliveredCheckpoint = nil
        guard copied else { return }
        for file in RunArtifacts.selection(files) where !file.path.hasSuffix(".safetensors") {
            // Samples and settings accompany the checkpoint; the trainer may be rewriting one now.
            try requireCurrentAgentStart(revision)
            try? await download(file, runID: result.runID, into: folder, agent: agent)
        }
    }

    /// Returns false for a file the trainer is still writing: listed, but not a finished checkpoint yet.
    private func saveCheckpoint(
        _ file: RunFile, runID: String, into folder: URL, agent: any PodAgent
    ) async throws -> Bool {
        let destination = folder.appendingPathComponent(file.path)
        let available = try? folder.deletingLastPathComponent().deletingLastPathComponent()
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
        if let available, available < Int64(file.size) + 1_000_000_000 {
            throw StudioError.message("This Mac has too little free space to save the checkpoint "
                + "\((file.path as NSString).lastPathComponent).")
        }
        try await download(file, runID: runID, into: folder, agent: agent)
        // A half-written file can match its listed checksum, but its header promises more bytes.
        guard (try? SafetensorsHeader.read(at: destination)) != nil else {
            try? FileManager.default.removeItem(at: destination)
            return false
        }
        deliveredCheckpoints[folder.path + "/" + file.path] = file.sha256
        return true
    }

    private func recordDelivery(_ checkpoint: DeliveredCheckpoint, runID: String) {
        guard var current = result, current.runID == runID else { return }
        if let known = current.deliveredCheckpoint?.file {
            // An older checkpoint reaching the Hub must not replace a newer one already on this Mac.
            guard known.sha256 != checkpoint.file.sha256,
                  RunArtifacts.newest([known, checkpoint.file])?.sha256 == checkpoint.file.sha256 else { return }
        }
        current.deliveredCheckpoint = checkpoint
        result = current
        updateResult(current.state)
    }

    /// What a stop would delete now. Training itself is not listed: only its finished checkpoints are.
    var outputsLostByStopping: [String] {
        guard usesTemporaryStorage, hasRunningPod, let pod else { return [] }
        var lost = [undeliveredCheckpoint].compactMap(\.self).map {
            "the checkpoint " + DeliveredCheckpoint(file: $0).label
        }
        if trainingOnTemporaryStorage != nil, checkpointDeliveryFailure != nil, lost.isEmpty {
            lost.append("checkpoints that could not be checked")
        }
        if let result, result.state == .pending, resultIsOnThisPod(result) { lost.append("the trained model") }
        if let generation, generation.state == .pending, generation.volumeID == currentVolumeID {
            lost.append("the finished comparison")
        }
        return lost + (computeJobs?.uncollectedOutputs(on: pod.id, kinds: [.referenceBuild, .upscale]) ?? [])
    }

    func requireNothingLostByStopping() throws {
        let lost = outputsLostByStopping
        guard lost.isEmpty else {
            throw StudioError.message("Switching stops this cloud GPU and deletes its temporary files. First save "
                + lost.joined(separator: ", ") + ".")
        }
    }

    var switchingFilesSentence: String {
        guard !usesTemporaryStorage else { return "Switching deletes the current GPU's temporary files." }
        return "Workspace files stay on the current disk. " + undeliveredPodOutputs.joined(separator: ", ")
            + " Storage charges continue on the stopped disk."
    }

    /// Whether Stop has to ask first.
    var stopNeedsDecision: Bool {
        resultNeedsSaving || !outputsLostByStopping.isEmpty
    }

    /// Saves the newest finished checkpoint before a requested stop. Returns false, with the reason as the
    /// message, while a stop would still delete finished work; limits never come through here, so they stop
    /// on time.
    func saveCheckpointsBeforeStop() async -> Bool {
        guard usesTemporaryStorage, hasRunningPod, !demoMode else { return true }
        let target = pod?.id
        if trainingOnTemporaryStorage != nil {
            message = "Saving the newest checkpoint before stopping. The cloud GPU bills until then."
            // A delivery already running may have listed the run before its newest checkpoint.
            if checkpointDeliveryTask != nil { try? await deliverCheckpoints() }
            try? await deliverCheckpoints()
        }
        guard pod?.id == target, !isStopping else { return false }
        let lost = outputsLostByStopping
        guard lost.isEmpty else {
            message = "Not stopped: stopping now deletes " + lost.joined(separator: ", ")
                + ". The cloud GPU is still running and billing. Save first, or choose Stop everything to stop "
                + "without saving." + (checkpointDeliveryFailure.map { " " + $0 } ?? "")
            return false
        }
        return true
    }

    /// RunPod erased this pod's files. Records what had already left it and what did not.
    func settleErasedStorage() {
        guard usesTemporaryStorage, let pod else { return }
        checkpointDeliveryTask?.cancel()
        let volume = "pod:" + pod.id
        var notes: [String] = []
        if let current = result, resultIsOnThisPod(current), [.training, .pending].contains(current.state) {
            let delivered = current.deliveredCheckpoint
            if let delivered, let index = runHistory.firstIndex(where: { $0.runID == current.runID }),
               delivered.folder != nil { runHistory[index].retrievedCheckpoint = delivered.file }
            let finished = current.state == .pending
            notes.append(Self.erasureNote(current, finished: finished))
            updateResult(Self.settled(current))
        }
        for index in runHistory.indices where runHistory[index].volumeID == volume {
            guard let old = runHistory[index].result, [.training, .pending].contains(old.state) else { continue }
            runHistory[index].result?.state = Self.settled(old)
        }
        let failure = "The cloud GPU stopped before these outputs were saved. Its temporary files are gone."
        if generation?.volumeID == volume, [.generating, .pending].contains(generation?.state) {
            generation?.state = .failed
            generation?.failure = failure
            notes.append("The comparison was not saved before the stop.")
        }
        for index in generations.indices where generations[index].volumeID == volume
            && [.generating, .pending].contains(generations[index].state) {
            generations[index].state = .failed
            generations[index].failure = failure
        }
        saved?.adoptedOutputsUnsettled = false
        undeliveredCheckpoint = nil
        checkpointDeliveryFailure = nil
        erasedStorageNote = notes.isEmpty ? nil : notes.joined(separator: " ")
        saveProjectRecord()
    }

    private static func settled(_ result: TrainingResult) -> TrainingResult.State {
        if let folder = result.localFolder ?? result.deliveredCheckpoint?.folder { return .saved(folder: folder) }
        return result.deliveredCheckpoint == nil ? .failed : .pushed(repo: result.outputRepo)
    }

    private static func erasureNote(_ result: TrainingResult, finished: Bool) -> String {
        if let folder = result.localFolder { return "The trained model is saved in \(folder)." }
        guard let delivered = result.deliveredCheckpoint else {
            return finished ? "The trained model was not saved before the stop."
                : "Training had no saved checkpoint when it stopped."
        }
        return "The checkpoint at \(delivered.label) is "
            + (delivered.folder.map { "saved in \($0)" } ?? "published to \(result.outputRepo)")
            + ". Anything newer is gone."
    }

    var stoppedFilesSentence: String {
        usesTemporaryStorage ? temporaryStorageExplanation : "Workspace files remain; storage charges continue."
    }

    var temporaryStorageExplanation: String {
        if hasRunningPod {
            return "This cloud GPU uses temporary storage: stopping it deletes its files. " + (checkpointStatus ?? "")
        }
        return (erasedStorageNote.map { $0 + " " } ?? "")
            + "This cloud GPU kept no files, so nothing is billed while it is stopped."
    }

    /// One line on where the run's newest checkpoint is.
    var checkpointStatus: String? {
        guard let result = trainingOnTemporaryStorage else { return nil }
        if let checkpointDeliveryFailure { return "Checkpoints are not being saved: " + checkpointDeliveryFailure }
        guard let delivered = result.deliveredCheckpoint else {
            return "Each checkpoint is " + (result.destination == .hub ? "published to \(result.outputRepo)"
                : "copied to this Mac") + " as it finishes."
        }
        return "Newest checkpoint " + (delivered.folder == nil ? "published to \(result.outputRepo)"
            : "saved on this Mac") + ": \(delivered.label)."
    }
}
