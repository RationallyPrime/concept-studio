import ConceptCore
import CryptoKit
import Foundation

/// Where a training run's result ended up. Persisted with the pod record, under its own key so it
/// outlives Remove (the run stays on the network volume), and in the project's app file.
struct TrainingResult: Codable, Equatable {
    enum Destination: String, Codable {
        /// Published to the chosen model repo, by the trainer or by the app's post-training push.
        case hub
        /// Downloaded through the agent into `<project>/results/<run-id>/`.
        case download
    }

    enum State: Codable, Equatable {
        case training
        /// Finished with output still awaiting delivery, including checkpoint uploads after a Mac copy was saved.
        case pending
        case pushed(repo: String)
        case saved(folder: String)
        /// Ended without producing a LoRA.
        case failed
    }

    let runID: String
    var outputRepo: String
    /// The repository privacy chosen when the run started; nil in records written before it was kept.
    var isPrivate: Bool?
    var destination: Destination
    /// The network volume holding `/workspace/runs/<run-id>`.
    let volumeID: String
    var state: State
    // A stopped GPU keeps its result pending for later checkpoint retrieval.
    // Keep the training attempt separate so retrieval cannot report its end twice.
    enum ReportedAttempt: Codable, Equatable { case started(Date), ended }
    var reportedAttempt: ReportedAttempt?
    /// A verified Mac copy saved while the intended Hub publication is still pending.
    var localFolder: String?
    /// The newest checkpoint that left a temporary cloud GPU before the run ended.
    var deliveredCheckpoint: DeliveredCheckpoint?

    var savedFolder: String? {
        if case let .saved(folder) = state { return folder }
        return localFolder
    }

    var summary: String {
        switch state {
        case .training: "Training"
        case .pending: localFolder == nil ? "Finished; not yet saved" : "Saved on this Mac. Hub publication is pending."
        case let .pushed(repo): "Published to \(repo)"
        case let .saved(folder): "Saved to \(folder)"
        case .failed: "Ended without a trained model"
        }
    }
}

enum RunArtifacts {
    /// Where a saved run keeps its training logs, as the pushed Hub repo does.
    static let logsFolder = "logs"

    static func validRunID(_ value: String) -> Bool {
        value.range(of: "\\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\\z", options: .regularExpression) != nil
    }

    private static let keptExtensions: Set = ["safetensors", "yaml", "yml", "json", "txt", "log"]
    private static let sampleExtensions: Set = ["png", "jpg", "jpeg", "webp", "mp4", "gif"]

    /// What a user keeps from a run: the final LoRA (newest when several checkpoints exist), the
    /// trainer's emitted config and run files, and any samples. Event files and LTX's preprocessed
    /// latents stay on the volume.
    static func selection(_ files: [RunFile]) -> [RunFile] {
        let usable = usable(files), weights = usable.filter { $0.path.hasSuffix(".safetensors") }
        guard let final = newest(weights) else { return [] }
        let others = usable.filter { file in
            let ext = (file.path as NSString).pathExtension.lowercased()
            let isSample = file.path.split(separator: "/").contains("samples") && sampleExtensions.contains(ext)
            return ext != "safetensors" && (keptExtensions.contains(ext) || isSample)
        }
        return [final] + weights.filter { $0.path.hasPrefix("_kept/") && $0.path != final.path } + others
    }

    /// Newest by modification time (the agent's `modified_at`); on a tie, or when a time is
    /// missing, the un-numbered final file beats a checkpoint and a later step beats an earlier one.
    static func newest(_ weights: [RunFile]) -> RunFile? {
        let timed = weights.allSatisfy { $0.modifiedAt != nil }
        func rank(_ path: String) -> (Int, Int) {
            checkpointStep(in: path).map { (0, $0) } ?? (1, 0)
        }
        return weights.max { left, right in
            if timed, left.modifiedAt != right.modifiedAt { return left.modifiedAt! < right.modifiedAt! }
            return rank(left.path) < rank(right.path)
        }
    }

    /// AI Toolkit appends an underscore and a numeric step. A run ID’s trailing hex digits are part of its name.
    static func checkpointStep(in path: String) -> Int? {
        let stem = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        guard let separator = stem.lastIndex(of: "_") else { return nil }
        let digits = stem[stem.index(after: separator)...]
        let isStep = digits.count >= 3 && digits.allSatisfy { $0.isASCII && $0.isNumber }
        return isStep ? Int(digits) : nil
    }

    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Keeps the Mac out of idle sleep (and the app out of App Nap) while a cloud GPU works, so spending guards run and
/// serverless results are collected in time. Closing the lid without an external display still sleeps the Mac.
@MainActor
final class SleepAssertion {
    private let begin: () -> any NSObjectProtocol
    private let end: (any NSObjectProtocol) -> Void
    private var activity: (any NSObjectProtocol)?

    init(begin: @escaping () -> any NSObjectProtocol, end: @escaping (any NSObjectProtocol) -> Void) {
        self.begin = begin
        self.end = end
    }

    static func system() -> SleepAssertion {
        SleepAssertion(
            begin: {
                ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiated, .idleSystemSleepDisabled],
                    reason: "A cloud GPU is working. Its spending limits and results need this Mac awake."
                )
            },
            end: { ProcessInfo.processInfo.endActivity($0) }
        )
    }

    var isHeld: Bool {
        activity != nil
    }

    func hold(_ wanted: Bool) {
        if wanted, activity == nil {
            activity = begin()
        } else if !wanted, let activity {
            end(activity)
            self.activity = nil
        }
    }
}

extension GPUWorkspace {
    /// Names the RunPod key in use without keeping it (see `SavedPod.runpodKey`).
    var runpodKeyFingerprint: String {
        SavedPod.fingerprint((provider as? RunPodProvider)?.key ?? "")
    }

    /// Finds running pods this app created that the local record does not know about (a record
    /// lost to a crash between create and save, reset defaults, another Mac) and puts the newest
    /// under the budget and idle guards; the rest are listed in `strayPods`.
    func reconcile() async {
        guard let provider, compute?.isStarting != true else { return }
        let requestingKey = runpodKeyFingerprint
        let initialPodID = pod?.id
        let found: [RentedPod]
        do {
            if let compute {
                let owned = try await compute.ownedPods(provider)
                guard !compute.isStarting, initialPodID == pod?.id,
                      requestingKey == runpodKeyFingerprint else { return }
                found = try compute.recover(owned, account: requestingKey)
            } else { found = try await provider.list() }
            guard requestingKey == runpodKeyFingerprint else { return }
        } catch {
            guard requestingKey == runpodKeyFingerprint else { return }
            reconciledAccount = nil
            reconciled = false // the next configure (key or settings change) tries again
            let warning = "Could not check your RunPod account for cloud GPUs this app left running "
                + "(\(error.localizedDescription)). Open the RunPod console to make sure nothing is billing."
            message = warning
            failure = warning
            return
        }
        reconciledAccount = requestingKey
        await reconcileTrackedPod(found, provider: provider, requestingKey: requestingKey)
        guard requestingKey == runpodKeyFingerprint, compute?.isStarting != true else { return }
        let running = found.filter { compute == nil ? $0.isRunning : $0.mayBeBilling }
        if pod == nil, let adopted = running.first(where: { $0.name?.hasPrefix(CockpitPodRental.namePrefix) != true }) {
            keepsRunningWhenIdle = false
            rentsCaptionServer = false
            let now = billingDate()
            saved = SavedPod(
                pod: adopted, started: now, lastObservedGPUCostUSD: 0, lastObservedRunningAt: now,
                hourlyRate: adopted.cost, budget: budget, trainer: trainer,
                runID: "", runpodKey: requestingKey,
                idleMinutes: Self.normalizedIdleMinutes(idleMinutes),
                volumeID: adopted.volumeID ?? "pod:" + adopted.id, hubTokenOnPod: false,
                cloud: adopted.resolvedCloud, adoptedPendingWatchdogReconcile: true
            )
            saved?.temporaryStorage = adopted.keepsNoFiles
            pod = adopted
            recordVerifiedProviderPod(adopted, keyFingerprint: requestingKey)
            restoreAgentToken(podID: adopted.id)
            connectAgent(adopted)
            lastActivity = Date()
            persist()
            watch()
            message = "Found a running cloud GPU this app created (\(adopted.name ?? adopted.id)) that this Mac "
                + "had lost track of. Its spending limit and idle stop apply from now; stop it if you do not need it."
        }
        if let compute {
            do {
                try compute.rememberDiscovered(found, account: requestingKey)
            } catch { failure = error.localizedDescription }
        }
        strayPods = running.filter { $0.id != pod?.id }
        compute?.refreshAwake()
        if !strayPods.isEmpty {
            message = "\(strayPods.count) more running cloud GPU(s) from this app are billing on your RunPod "
                + "account. Stop them below or in RunPod."
        }
        await pruneAgentSecrets(provider, keyFingerprint: requestingKey)
    }

    private func reconcileTrackedPod(_ found: [RentedPod], provider: any GPUProvider, requestingKey: String) async {
        // A saved cloud GPU removed outside the app (RunPod console, another tool) would otherwise sit here as
        // "stopped", keeping Rent disabled until someone presses Remove for a pod that no longer exists.
        // Only a pod rented under this same key is known to be gone; under another key it may still run and bill
        // in another account, so the record (and with it Stop, the budget and the idle stop) is kept.
        // The record is read before the await: another reconcile may forget it meanwhile.
        if !demoMode, let current = pod, let record = saved, !found.contains(where: { $0.id == current.id }),
           await (try? provider.exists(id: current.id)) == false, pod?.id == current.id,
           requestingKey == runpodKeyFingerprint {
            if !record.runpodKey.isEmpty, record.runpodKey == requestingKey,
               record.stopAwaitingReadback != true, record.pod.status != "STARTING" {
                await forgetPod(current)
                message = "RunPod has no cloud GPU \(current.id) any more, so this app no longer tracks it."
            } else {
                message = "RunPod has no cloud GPU \(current.id) under the current key. If it was rented with "
                    + "another RunPod account, switch back to that key to control it; otherwise remove it here."
            }
        } else if !demoMode, requestingKey == runpodKeyFingerprint, var record = saved, record.runpodKey.isEmpty,
                  found.contains(where: { $0.id == record.pod.id }) {
            record.runpodKey = requestingKey
            saved = record
        }
        guard requestingKey == runpodKeyFingerprint else { return }
        if let current = pod, let updated = found.first(where: { $0.id == current.id }),
           updated.isRunning != current.isRunning, saved?.resumeUnconfirmed != true,
           saved?.runpodKey == requestingKey {
            if !updated.mayBeBilling { freezePodCost(stoppedRate: updated.cost) }
            pod = updated
            persist()
            if updated.isRunning { connectAgent(updated); watch() }
        }
    }

    /// Removes agent secrets that no pod references any more: a removal that failed, or a pod
    /// removed in the RunPod console. The current pod's secret is kept even if the listing lags.
    private func pruneAgentSecrets(_ provider: any GPUProvider, keyFingerprint: String) async {
        guard let orphans = try? await provider.orphanedSecrets(prefix: PodSecrets.agentPrefix) else { return }
        for name in orphans
            where name != compute?.store.records.pending?.agentSecret && name != saved?.agentSecret && !keptPods
            .contains(where: { $0.agentSecret == name }) {
            guard keyFingerprint == runpodKeyFingerprint else { return }
            try? await provider.deleteSecret(name: name)
        }
    }

    func stopStrayPod(id: String) async {
        guard let provider else { return }
        do {
            let account = runpodKeyFingerprint
            guard strayPods.contains(where: { $0.id == id }) else { return }
            try await provider.stop(id: id)
            let readback = try await provider.status(id: id)
            guard readback.id == id, readback.status == "EXITED", account == runpodKeyFingerprint else {
                throw StudioError.message("RunPod has not confirmed this GPU stopped.")
            }
            if let compute {
                try compute.rememberDiscovered([readback], account: account)
                try compute.jobs.confirmStopped(podID: id, temporaryOutputs: readback.keepsNoFiles == true)
            }
            if let index = keptPods.firstIndex(where: { $0.pod.id == id && $0.runpodKey == account }) {
                keptPods[index].pod = readback
                persistKeptPods()
            }
            strayPods.removeAll { $0.id == id }
            compute?.refreshAwake()
            message = "RunPod confirmed that cloud GPU stopped."
                + (readback.keepsNoFiles == true ? " Its temporary files are gone." : " Its saved storage remains.")
        } catch { message = error.localizedDescription }
    }

    /// Moves the latest run's result on once its trainer has stopped: a run pushed on finish is
    /// done; anything else with weights on the volume is pending and retrieved automatically.
    func settleResult(_ agent: any PodAgent, services: [AgentService]) async throws {
        guard let result, resultIsOnThisPod(result) else { return }
        switch result.state {
        case .training:
            let trainers = services.filter { $0.name.hasPrefix("trainer-") }
            let own = trainers.first { $0.runID == result.runID }
            if own?.active == true { return }
            // No trainer reports the run when the agent restarted (its state is in memory only);
            // the files on the volume then decide.
            if own == nil, trainers.contains(where: \.active) { return }
            let run = runHistory.first { $0.runID == result.runID }
                ?? saved?.run.flatMap { $0.runID == result.runID ? $0 : nil }
            if own?.state == "exited", result.destination == .hub,
               run?.params["hub"]?.objectValue?["push_on_finish"]?.boolValue == true {
                endTraining(run, .pushed(repo: result.outputRepo), service: own)
                message = "Training finished and the LoRA was published to \(result.outputRepo)."
                return
            }
            let hasWeights = try await !RunArtifacts.selection(agent.runFiles(runID: result.runID)).isEmpty
            let hasPendingCheckpoints = if !hasWeights, result.destination == .hub {
                try await agent.hasPendingCheckpoints(runID: result.runID) == true
            } else { false }
            guard hasWeights || hasPendingCheckpoints else {
                endTraining(run, .failed, service: own)
                message = hubDownloadIssue ?? "The run ended without a trained model. Read its log for the cause."
                return
            }
            endTraining(run, .pending, service: own)
            message = "Training finished. Saving the LoRA before the cloud GPU can be stopped."
            startAutomaticRetrieval()
        case .pending:
            startAutomaticRetrieval()
        default:
            return
        }
    }

    /// True while this pod holds unsaved outputs or checkpoint uploads awaiting publication.
    var resultNeedsSaving: Bool {
        if let generation, generation.state == .pending, hasRunningPod,
           generation.volumeID == currentVolumeID { return true }
        guard let result, result.state == .pending, hasRunningPod else { return false }
        return resultIsOnThisPod(result)
    }

    /// True while the latest run on this pod's volume has not been settled (still training, or its
    /// trainer exited and the check of its files has not succeeded yet).
    var resultUnsettled: Bool {
        if let generation, generation.state == .generating, hasRunningPod,
           generation.volumeID == currentVolumeID { return true }
        guard let result, result.state == .training, hasRunningPod else { return false }
        return resultIsOnThisPod(result)
    }

    func resultIsOnThisPod(_ result: TrainingResult) -> Bool {
        result.volumeID.isEmpty || currentVolumeID.isEmpty || result.volumeID == currentVolumeID
    }

    func startAutomaticRetrieval() {
        guard retrievalTask == nil, !isBusy, !isStopping,
              Date().timeIntervalSince(lastAutomaticRetrieval) >= automaticRetrievalInterval else { return }
        lastAutomaticRetrieval = Date()
        retrievalTask = Task {
            await self.retrieveResult()
            self.retrievalTask = nil
        }
    }

    /// Saves a pending result: pushes it when it was meant for the Hub (falling back to a download
    /// if the push fails), else downloads it through the agent and verifies every file's sha256.
    func retrieveResult() async {
        await perform {
            if self.generation?.state == .pending { try await self.retrieveGeneration() }
            if self.result?.state == .pending { try await self.retrievePendingResult() }
            if self.usesTemporaryStorage { try await self.deliverCheckpoints() }
        }
    }

    /// Saves the run's training logs under `logs/` in `folder`, as the Hub repo carries them, and returns how many it
    /// saved, or nil when it could not. The logs are a record beside the model, not the model: a computer whose image
    /// predates the log route, or a log that changed while it downloaded, leaves the saved model in place.
    func saveRunLogs(runID: String, into folder: URL, agent: any PodAgent) async throws -> Int? {
        do {
            let files = try await agent.runLogFiles(runID: runID)
            for file in files {
                try Task.checkCancellation()
                message = "Saving the training log \(file.path)…"
                try await download(file, runID: runID, into: folder, agent: agent, log: true)
            }
            return files.count
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }

    /// The sentence after "saved to <folder>." about the logs `saveRunLogs` saved.
    nonisolated static func logsSentence(_ saved: Int?) -> String {
        guard let saved else {
            return " Its training logs could not be saved here; they stay on the cloud GPU's storage."
        }
        return saved > 0 ? " Its training logs are in the logs folder beside it." : ""
    }

    /// Saves one run file into `folder`. A `log` file comes from the run's logs and lands under `logs/`.
    func download(
        _ file: RunFile, runID: String, into folder: URL, agent: any PodAgent, log: Bool = false
    ) async throws {
        let manager = FileManager.default
        guard RunArtifacts.validRunID(runID) else { throw StudioError.message("Invalid saved run identifier.") }
        let localPath = log ? RunArtifacts.logsFolder + "/" + file.path : file.path
        let root = folder.resolvingSymlinksInPath().standardizedFileURL
        let destination = root.appendingPathComponent(localPath).standardizedFileURL
        // Foundation can leave a nonexistent leaf unresolved. Inspect every existing parent
        // before creating directories, so a nested symlink cannot redirect that creation.
        let parts = localPath.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.contains(where: { ["", ".", ".."].contains(String($0)) }) else {
            throw StudioError.message("The cloud GPU listed an invalid run file: \(file.path).")
        }
        var parent = root
        for part in parts.dropLast() {
            parent.appendPathComponent(String(part))
            if (try? manager.destinationOfSymbolicLink(atPath: parent.path)) != nil {
                throw StudioError.message("The run file's parent is a symbolic link: \(file.path).")
            }
        }
        guard destination.path.hasPrefix(root.path + "/"),
              destination.deletingLastPathComponent().resolvingSymlinksInPath().path.hasPrefix(root.path + "/")
              || destination.deletingLastPathComponent().resolvingSymlinksInPath().path == root.path,
              destination.resolvingSymlinksInPath().path.hasPrefix(root.path + "/"),
              (try? manager.destinationOfSymbolicLink(atPath: destination.path)) == nil else {
            throw StudioError.message("The cloud GPU listed a file outside the run: \(file.path).")
        }
        if let values = try? destination.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
           values.isRegularFile == true, values.fileSize == file.size,
           try RunArtifacts.sha256(of: destination) == file.sha256.lowercased() {
            return
        }
        try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let partial = destination.appendingPathExtension("part")
        // A stale partial is disposable; remove it before the downloader opens it.
        try? manager.removeItem(at: partial)
        defer { try? manager.removeItem(at: partial) }
        if log {
            try await agent.downloadLogFile(runID: runID, path: file.path, to: partial)
        } else {
            try await agent.download(runID: runID, path: file.path, to: partial)
        }
        guard try RunArtifacts.sha256(of: partial) == file.sha256.lowercased() else {
            throw StudioError.message("\(file.path) arrived damaged (checksum mismatch). Retrieve it again.")
        }
        if manager.fileExists(atPath: destination.path) {
            _ = try manager.replaceItemAt(destination, withItemAt: partial)
        } else {
            try manager.moveItem(at: partial, to: destination)
        }
    }

    /// Keeps an unfinished or unsaved result under its own key so it outlives Remove: the run stays
    /// on the network volume and the next computer on that volume retrieves it.
    func persistResult() {
        guard !demoMode else { return }
        if let result, [.training, .pending].contains(result.state),
           let data = try? JSONEncoder().encode(result) {
            preferences.set(data, forKey: Self.pendingResultKey)
        } else {
            preferences.removeObject(forKey: Self.pendingResultKey)
        }
    }

    func forgetResult() {
        result = nil
        persist()
        persistResult()
        scheduleWatchdogSync()
    }

    func updateResult(_ state: TrainingResult.State) {
        guard var result else { return }
        result.state = state
        self.result = result
        do {
            if let origin = try computeJobs?.origin(ofTrainingRun: result.runID) {
                let scoped = origin.startAccessingSecurityScopedResource()
                defer { if scoped { origin.stopAccessingSecurityScopedResource() } }
                try saveDeliveredResult(result, to: origin)
            } else { saveProjectRecord() }
        } catch { failure = error.localizedDescription }
        syncComputeResult(result)
        persist()
        persistResult()
        scheduleWatchdogSync()
    }

    func acknowledgeAdoptedOutputs(forPodID id: String) {
        guard pod?.id == id, saved?.pod.id == id, saved?.adoptedOutputsUnsettled == true else { return }
        saved?.adoptedOutputsUnsettled = false
        persist()
        scheduleWatchdogSync()
    }

    func resultsFolder(for runID: String, origin: URL? = nil) throws -> URL {
        guard RunArtifacts.validRunID(runID) else { throw StudioError.message("Invalid saved run identifier.") }
        let base: URL = if let projectFolder = origin ?? projectFolder {
            projectFolder.appendingPathComponent("results")
        } else if demoMode {
            FileManager.default.temporaryDirectory.appendingPathComponent("ConceptStudio-demo-results")
        } else {
            try FileManager.default.url(
                for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
            ).appendingPathComponent("ConceptStudio/results")
        }
        let parent = base.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        let root = parent.appendingPathComponent(base.lastPathComponent).standardizedFileURL
        let folder = root.appendingPathComponent(runID, isDirectory: true).standardizedFileURL
        guard root.resolvingSymlinksInPath().path == root.path,
              folder.resolvingSymlinksInPath().path == folder.path else {
            throw StudioError.message("The project results folder points outside its saved location.")
        }
        return folder
    }

    func loadProjectRecord() {
        nativeRecipe = nil
        nativeRecipeOriginal = nil
        initialCheckpoint = nil
        generations = []
        reportGroups = []
        trainingReports = []
        selectedReportGroupID = ""
        reportSetupFailure = nil
        selectedHistoryRunID = ""
        repeatSourceRunID = ""
        let record = projectFolder.map(ProjectTrainingRecord.load(from:)) ?? ProjectTrainingRecord()
        fittingDigest = record.fittingDigest
        trainAudio = record.trainAudio
        trainsFromPublishedDataset = record.usesPublishedDataset
        restoreTrainingModel(record.trainingModel)
        runHistory = record.runs
        guard let projectFolder else { return }
        do { try computeJobs?.adoptTrainingHistory(
            runHistory,
            in: projectFolder,
            active: result?.runID,
            podID: hasRunningPod ? pod?.id : nil
        ) } catch {
            failure = error.localizedDescription
        }
        generations = record.comparisons
        reportGroups = record.reportGroups
        trainingReports = record.reports.map { report in
            var report = report
            if report.state == .running { report.state = .waiting }
            return report
        }
        selectedReportGroupID = record.selectedReportGroupID ?? reportGroups.last?.id ?? ""
        selectedHistoryRunID = runHistory.last?.runID ?? ""
        if generation == nil {
            generation = generations.last { [.generating, .pending].contains($0.state) }
        }
        if result == nil {
            result = record.results.last { [.training, .pending].contains($0.state) }
        }
    }

    @discardableResult
    func saveProjectRecord() -> Bool {
        guard !demoMode, let projectFolder else { return false }
        var record = ProjectTrainingRecord.load(from: projectFolder)
        record.fittingDigest = fittingDigest
        record.trainAudio = trainAudio
        record.trainingModel = trainingModelChosen ? baseModel : nil
        record.usesPublishedDataset = trainsFromPublishedDataset
        if let result, projectOwnsRun(result.runID) {
            record.results.removeAll { $0.runID == result.runID }
            record.results.append(result)
        }
        captureRunProgress()
        record.runs = runHistory
        if let generation, projectOwnsRun(generation.sourceRunID) {
            generations.removeAll { $0.runID == generation.runID }
            generations.append(generation)
        }
        record.comparisons = generations
        record.reportGroups = reportGroups
        record.reports = trainingReports
        record.selectedReportGroupID = selectedReportGroupID.isEmpty ? nil : selectedReportGroupID
        do {
            try record.save(to: projectFolder)
            return true
        } catch {
            message = "Could not record the training result in the project folder: \(error.localizedDescription)"
            return false
        }
    }

    /// A global pod restore keeps costs and pending outputs under control; only a project's
    /// existing run/result record authorizes writing those artifacts into that project.
    func projectOwnsRun(_ id: String) -> Bool {
        if runHistory.contains(where: { $0.runID == id }) { return true }
        guard let projectFolder else { return false }
        return ProjectTrainingRecord.load(from: projectFolder).results.contains { $0.runID == id }
    }
}
