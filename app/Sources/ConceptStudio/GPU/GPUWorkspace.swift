import ConceptCore
import Foundation
import Observation

@MainActor @Observable
final class GPUWorkspace {
    @ObservationIgnored var computeJobs: ComputeJobList?
    @ObservationIgnored var telemetry: StudioTelemetry = .shared
    let billingDate: () -> Date
    let demoMode: Bool
    var offers: [GPUOffer] = []
    var volumes: [GPUVolume] = []
    /// The chosen offer's `GPUOffer.id`, which names its cloud as well as its GPU type.
    var selectedGPU = ""
    /// Filters above the cloud GPU list. Each change keeps the selection on a GPU the list still offers.
    var includeCommunityCloud = false {
        didSet { selectAvailableOffer() }
    }

    var inStockOnly = false
    /// Graphics memory in decimal GB; 0 shows every size.
    var minimumMemoryFilter = 0 {
        didSet { selectAvailableOffer() }
    }

    var selectedVolume = ""
    var gpuCount = 1
    static let defaultRentalBudget = 10.0
    static let defaultIdleMinutes = 15
    var budget = GPUWorkspace.defaultRentalBudget
    var runBudget = 10.0
    /// The AI app's job the next rental is for.
    @ObservationIgnored var agentJob: UUID?
    var idleMinutes = GPUWorkspace.defaultIdleMinutes {
        didSet {
            let normalized = Self.normalizedIdleMinutes(idleMinutes)
            if idleMinutes != normalized {
                idleMinutes = normalized
                return
            }
            persist()
            if oldValue != idleMinutes { scheduleWatchdogSync() }
        }
    }

    var keepsRunningWhenIdle = false {
        didSet {
            persist()
            if oldValue != keepsRunningWhenIdle { scheduleWatchdogSync() }
        }
    }

    var pod: RentedPod? {
        didSet {
            if oldValue?.id == pod?.id, oldValue?.mayBeBilling == true, pod?.mayBeBilling == false {
                recordInterruptedTraining(at: billingDate())
                settleErasedStorage()
            }
            if oldValue?.id != pod?.id || oldValue?.isRunning != pod?.isRunning {
                agentStartRevision += 1
                agentReadyAt = nil
                serviceInventory = nil
                lastServiceReportAt = nil
                plan = nil
                agentSupportsWatchdog = false
                agentHasPodEnvKey = false
                agentSupportsRenewableOutputHold = false
                agentSupportsScopedBudgets = false
                agentHealthCheckedRevision = -1
                watchdogStateSettledRevision = -1
                watchdogSyncError = nil
                watchdogNeedsIdleReset = false
                watchdogSyncTask?.cancel()
                watchdogSyncTask = nil
                if oldValue?.id != pod?.id || pod?.isRunning == true || pod == nil {
                    watchdogStatus = nil
                    lastWatchdogTrigger = nil
                    acknowledgedWatchdogKeyFingerprint = nil
                }
                if oldValue?.id != pod?.id || pod == nil {
                    verifiedPodKeyFingerprint = nil
                    verifiedPodCloud = nil
                    verifiedPodImage = nil
                }
            }
            if let compute { compute.refreshAwake() } else { sleepGuard.hold(!demoMode && pod?.isRunning == true) }
            if oldValue?.id != pod?.id { (captionServerActive, captionServerInstalled) = (nil, true) }
            if pod?.isRunning == false { captionServerActive = false }
        }
    }

    var plan: TrainingPlan?
    var productionTemplate = PodTemplates.acceptedProduction
    var serviceInventory: [AgentService]?
    var lastServiceReportAt: Date?
    var agentReadyAt: Date?
    @ObservationIgnored var agentStartRevision = 0
    var agentSupportsWatchdog = false
    var agentHasPodEnvKey = false
    var agentSupportsRenewableOutputHold = false
    var agentSupportsScopedBudgets = false
    @ObservationIgnored var agentHealthCheckedRevision = -1
    @ObservationIgnored var watchdogStateSettledRevision = -1
    var watchdogStatus: PodWatchdogStatus?
    var lastWatchdogTrigger: PodWatchdogTrigger?
    var watchdogSyncError: String?
    @ObservationIgnored var watchdogNeedsIdleReset = false
    @ObservationIgnored var watchdogSyncTask: Task<Void, Never>?
    @ObservationIgnored var verifiedPodKeyFingerprint: String?
    @ObservationIgnored var verifiedPodCloud: GPUCloud?
    var verifiedPodImage: String?
    @ObservationIgnored var acknowledgedWatchdogKeyFingerprint: String?
    /// nil until this computer's service list has been read; never inferred from the GPU count.
    var captionServerActive: Bool?
    var captionServerInstalled = true // false once the agent reports no caption server in this image
    var rentsCaptionServer = false {
        didSet { selectAvailableOffer() }
    }

    /// The measured default caption model fits the 32 GB GPU recipe; custom models can set their requirement.
    var captionMemoryGB = 32 {
        didSet { selectAvailableOffer() }
    }

    var captionStartupProgress: String?
    var keptPods: [SavedPod] = []
    var storage: AgentStorageUsage?
    var message = "Refresh available cloud GPUs to see current prices."
    var isBusy = false
    var operationRevision = 0
    var isStopping = false
    var elapsedCost = 0.0
    /// The supported models. Every default below starts from its default model's row.
    @ObservationIgnored let modelTable: ModelTable
    var trainer: String {
        didSet {
            if oldValue != trainer, modelTable.exact(trainer: trainer, baseModel: baseModel) == nil {
                baseModel = modelTable.trainerDefault(trainer).modelRef
            }
        }
    }

    var baseModel: String
    /// Someone chose `baseModel` for this project. Until then it is only where the settings start.
    var trainingModelChosen = false
    /// Train from the dataset this project published, instead of uploading from this Mac.
    var trainsFromPublishedDataset = false
    /// The training length in the selected model's unit: steps, or passes over each item for an epochs row.
    var steps: Int
    var rank: Int
    var alpha: Int
    var batchSize: Int
    var accumulation: Int
    var nativeRecipe: NativeTrainingRecipe?
    var nativeRecipeOriginal: URL?
    var initialCheckpoint: URL?
    var learningRate: Double
    var checkpointEvery: Int
    var checkpointRetention: Int
    var checkpointPrecision: String
    /// Advanced's trainer settings, defaulting to the selected row's values.
    var trainerSettings: TrainerSettings
    var guidanceLoss = false
    /// The project's choice for H3 clip audio; still images never train audio.
    var trainAudio = true
    /// Advanced's H3 training adapter; nil follows the imported recipe, the repeated run or automatic.
    var trainingAdapterChoice: H3TrainingAdapter?
    var guidanceTargetText = GPUWorkspace.defaultGuidanceTarget

    /// Training resolution in pixels; one of `resolutionChoices`. Shown under Advanced.
    var trainingResolutions: [Int]

    /// Regularisation images drawn from the base model and trained beside the person's own (the row's
    /// `regularization` field). Only meaningful while the selected model offers it.
    var trainingAugmentation = TrainingAugmentation.none
    var squareAugmentationAllowed = false
    var regularizationOn = false
    var ownRegularizationImages = false
    var regularizationFolder: URL?
    /// A saved run may reuse its already captioned class folder on retained cloud storage.
    var regularizationRemotePath: String?
    var regularizationImages: Int
    var regularizationWeight: Double
    /// The offer the count and strength last followed, to tell a value the person edited from one still at a default.
    @ObservationIgnored var regularizationAligned: ModelRow.Regularization?
    /// Representation alignment (the row's `repa` field); off unless a row turns it on by default.
    var repaOn = false
    /// The open project's concepts as trigger → class noun. Regularisation images show the class nouns.
    var conceptClassNouns: [String: String] = [:]
    /// Set while the pod draws regularisation images, before the trainer reports its first measurement.
    var regularizationProgress: RegularizationProgress?

    /// Draw the four sample pictures before training and at every saved checkpoint. Off by default:
    /// sample file names have not been checked against a live run of each trainer.
    var samplesEnabled = false
    /// The monitored run's sample pictures, as last read from its cloud GPU.
    var sampleGrid: SampleGrid?
    var sampleGridSource: SampleGrid.Source?
    var sampleGridNote = ""
    /// The displayed pictures, including the first frame of each movie, keyed by remote path.
    var samplePictures: [String: URL] = [:]
    var unavailableSamples: Set<String> = []
    /// The assistant's last reading of those pictures.
    var sampleReading: SampleGridReading?
    var sampleReadingNote = ""
    var isReadingSamples = false
    @ObservationIgnored var sampleRefresh: Task<Void, Never>?
    /// This app session's own folder for those pictures; never shared with another session or run.
    @ObservationIgnored let samplePictureFolder = FileManager.default.temporaryDirectory
        .appendingPathComponent("concept-studio-samples-" + UUID().uuidString)
    var runID = ""
    static let defaultSeed = 42
    var seed = GPUWorkspace.defaultSeed
    var fittingDigest: String? {
        didSet { applyFittingSettings() }
    }

    var datasetRevision = ""
    var datasetContainsVideo = false
    /// How many images and clips the next run trains on; an epochs row turns passes into steps with it.
    var datasetItemCount = 0
    /// Those pictures and the length of each clip; nil when only the two facts above are known.
    var datasetMedia: TrainingMedia?
    var runHistory: [TrainingRun] = []
    var selectedHistoryRunID = ""
    var repeatSourceRunID = ""
    var generations: [GeneratedComparison] = []
    var reportGroups: [TrainingReportGroup] = []
    var trainingReports: [TrainingReport] = []
    var selectedReportGroupID = ""
    var reportSetupFailure: String?
    var activeReportRunID: String?
    @ObservationIgnored var reportTask: Task<Void, Never>?
    var generation: GeneratedComparison?
    var triggerWords = "NORA7"
    var profile: String
    var keepCaptionServer = false
    /// The model the caption server starts: Captioning's "My cloud GPU / custom server" model, remembered.
    var captionModel = ProviderChoices.defaultSelfHostedModel {
        didSet { if !demoMode { preferences.set(captionModel, forKey: Self.captionModelKey) } }
    }

    var points: [TrainingPoint] = []
    var logs = ""
    var trainingState = "Not started"
    /// The latest run's result and where it went.
    var result: TrainingResult?
    /// Running pods this app created that are not the one under its control (found on launch).
    var strayPods: [RentedPod] = []
    /// The open project; results without a Hub token are saved under `<project>/results/<run-id>/`.
    var projectFolder: URL? {
        didSet { if oldValue != projectFolder { loadProjectRecord() } }
    }

    /// The pod agent's bearer (also its vLLM key). Set only by renting, restoring or reconciling.
    var agentToken = ""
    /// A failure the window alert should show even when the GPU screen is not open.
    var failure: String?

    @ObservationIgnored let transport: any HTTPTransport
    @ObservationIgnored let preferences: UserDefaults
    @ObservationIgnored let secrets: any SecretStore
    @ObservationIgnored let uploader: any FileUploading
    @ObservationIgnored let downloader: any FileDownloading
    @ObservationIgnored let sleepGuard: SleepAssertion
    /// Observing the provider also catches replacement of one configured account with another.
    var provider: (any GPUProvider)?
    var hasProvider: Bool {
        provider != nil
    }

    /// A workspace without a published RefPack image uses its existing agent.
    @ObservationIgnored var serverlessWorkerImage: String? =
        ProcessInfo.processInfo.environment["CONCEPT_STUDIO_REFPACK_WORKER_IMAGE"]
            ?? RunPodServerless.releasedWorkerImage
    /// Queues a running job still needs, by endpoint ID. Their worker places are not lent to another queue.
    @ObservationIgnored var heldQueues: [String: Int] = [:]
    @ObservationIgnored var readyingQueue = false
    @ObservationIgnored var agent: (any PodAgent)?
    /// Observed: whether training reads a published dataset or uploads directly depends on it.
    var hubToken = ""
    /// The Mac account owns renewal. Presence selects OAuth; the pasted token is never its fallback.
    var hubOAuthToken: (@Sendable () async throws -> String)?
    /// A Logfire write token; pods rented while it is set trace to that project (pod/agent telemetry.py).
    var diagnosticsToken = ""
    @ObservationIgnored var imageName = ""
    @ObservationIgnored var sshPublicKey = ""
    @ObservationIgnored weak var compute: ComputeService?
    var saved: SavedPod?
    @ObservationIgnored var lastActivity = Date()
    /// The status line a failed refresh wrote; the next refresh that succeeds clears it.
    @ObservationIgnored var refreshFailureMessage: String?
    /// Work the app does for the computer outside `perform`, such as publishing the dataset it trains on.
    /// The idle stop waits for it and counts idle time from when it ends.
    @ObservationIgnored var appWorkInFlight = 0
    /// The stopped computer's host had no free GPU when asked to start; Remove and rent is the way out.
    var restartBlockedByHost = false
    @ObservationIgnored var monitorTask: Task<Void, Never>?
    @ObservationIgnored var operationTask: Task<Void, Never>?
    @ObservationIgnored var refreshTask: Task<Void, Never>?
    @ObservationIgnored var checkpointHubRefreshTask: Task<Void, Never>?
    @ObservationIgnored var checkpointHubRefresh: (runID: String, nextAttempt: Date, fingerprint: String?)?
    @ObservationIgnored var retrievalTask: Task<Void, Never>?
    @ObservationIgnored var lastAutomaticRetrieval = Date.distantPast
    @ObservationIgnored var checkpointDeliveryTask: Task<Void, any Error>?
    @ObservationIgnored var lastCheckpointCheck = Date.distantPast
    @ObservationIgnored var checkpointCheckInterval: TimeInterval = 30
    @ObservationIgnored var checkpointFreeBytes: (URL) -> Int64? = { volume in
        try? volume.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
    }

    /// Checksums of the checkpoints verified on this Mac since launch, by local path.
    @ObservationIgnored var deliveredCheckpoints: [String: String] = [:]
    /// Checksums seen on the Hub since launch, by model repository.
    @ObservationIgnored var publishedCheckpoints: [String: Set<String>] = [:]
    /// A checkpoint that has to leave the temporary cloud GPU and is nowhere else yet.
    var undeliveredCheckpoint: RunFile?
    var checkpointDeliveryFailure: String?
    var erasedStorageNote: String?
    /// The last request to move RunPod's stop time for the running GPU.
    var stopTimeAttempt = StopTimeAttempt()
    /// Minimum gap between automatic retrieval attempts after one fails.
    @ObservationIgnored var automaticRetrievalInterval: TimeInterval = 60
    @ObservationIgnored var historyRunID: String?
    @ObservationIgnored var reconciled = false
    var reconciledAccount: String?

    static let keptPodsKey = "ConceptStudio.keptPods"
    static let activePodKey = "ConceptStudio.activePod"
    static let pendingResultKey = "ConceptStudio.pendingResult"
    /// Set when the person chose temporary storage, so the Settings volume ID does not come back.
    static let noSavedStorageKey = "ConceptStudio.noSavedStorage"
    /// The network volume the person chose for new rentals. Without one, rentals use temporary storage.
    static let chosenVolumeKey = "ConceptStudio.chosenVolume"

    init(
        demoMode: Bool,
        transport: any HTTPTransport = URLSessionTransport(timeout: 45),
        preferences: UserDefaults,
        secrets: any SecretStore,
        downloader: any FileDownloading = URLSessionDownloader(),
        uploader: any FileUploading = URLSessionUploader(),
        keepAwake: SleepAssertion? = nil,
        modelTable: ModelTable = .shared,
        billingDate: @escaping () -> Date = Date.init
    ) {
        self.billingDate = billingDate
        self.demoMode = demoMode
        self.modelTable = modelTable
        let start = modelTable.defaultRow
        trainer = start.trainer
        baseModel = start.modelRef
        steps = start.recipe.length
        rank = start.recipe.rank
        alpha = start.recipe.alpha
        batchSize = start.recipe.batchSize
        accumulation = start.recipe.gradientAccumulation
        learningRate = start.recipe.learningRate
        checkpointEvery = start.recipe.checkpoints.every
        checkpointRetention = start.recipe.checkpoints.keep
        checkpointPrecision = modelTable.checkpointPrecision(for: start)
        trainerSettings = TrainerSettings(start)
        trainingResolutions = start.resolution.defaults
        let reference = modelTable.models.lazy.compactMap(\.regularization).first
        regularizationImages = reference?.images ?? 1
        regularizationWeight = reference?.weight ?? 1
        regularizationAligned = reference
        regularizationOn = start.regularization?.defaultOn ?? false
        ownRegularizationImages = start.regularization?.mode == .folder
        profile = start.captions.imageProfile
        self.transport = transport
        self.preferences = preferences
        self.secrets = secrets
        self.downloader = downloader
        self.uploader = uploader
        sleepGuard = keepAwake ?? .system()
        captionModel = Self.rememberedCaptionModel(preferences) ?? captionModel
        if demoMode {
            provider = DemoGPUProvider()
            imageName = "demo"
            message = "Demo cloud GPUs are simulated. No account, network or money is used."
        }
    }
}

extension GPUWorkspace {
    func configure(
        runpodKey: String, hubToken: String, diagnosticsToken: String = "", imageName _: String = "",
        networkVolumeID: String? = nil, hubOAuthToken: (@Sendable () async throws -> String)? = nil,
        sshPublicKey: String = ""
    ) throws {
        guard !demoMode else { return }
        let publicKey = try PodSSH.publicKey(sshPublicKey)
        let hadRunningPod = hasRunningPod
        let previousKeyFingerprint = runpodKeyFingerprint
        provider = runpodKey.isEmpty ? nil : RunPodProvider(key: runpodKey, transport: transport)
        let keyChanged = previousKeyFingerprint != runpodKeyFingerprint
        if keyChanged {
            reconciled = false
            reconciledAccount = nil
            watchdogStatus = nil
            acknowledgedWatchdogKeyFingerprint = nil
            verifiedPodKeyFingerprint = nil
            verifiedPodCloud = nil
            verifiedPodImage = nil
        }
        self.hubToken = hubToken
        self.hubOAuthToken = hubOAuthToken
        self.diagnosticsToken = diagnosticsToken
        imageName = ""
        self.sshPublicKey = publicKey
        if !prefersNoSavedStorage {
            selectedVolume = networkVolumeID ?? preferences.string(forKey: Self.chosenVolumeKey) ?? selectedVolume
        }
        if result == nil, let data = preferences.data(forKey: Self.pendingResultKey) {
            result = try? JSONDecoder().decode(TrainingResult.self, from: data)
            if let result, !RunArtifacts.validRunID(result.runID) { self.result = nil }
        }
        if let compute, keptPods.isEmpty { keptPods = compute.store.records.disks }
        if compute == nil, keptPods.isEmpty, let data = preferences.data(forKey: Self.keptPodsKey) {
            keptPods = (try? JSONDecoder().decode([SavedPod].self, from: data)) ?? []
        }
        let previous = compute?.store.records.training ?? (compute == nil ? preferences.data(forKey: Self.activePodKey)
            .flatMap { try? JSONDecoder().decode(SavedPod.self, from: $0) } : nil)
        if pod == nil, let previous {
            saved = previous
            pod = previous.pod
            elapsedCost = estimatedPodCost
            agentReadyAt = previous.pod.isRunning ? previous.agentReadyAt : nil
            rentsCaptionServer = previous.rentsCaptionServer
            budget = previous.budget
            if repeatSourceRunID.isEmpty, previous.pod.isRunning { trainer = previous.trainer }
            runID = previous.runID
            points = previous.points
            result = previous.result ?? result
            generation = previous.generation
            idleMinutes = Self.normalizedIdleMinutes(previous.idleMinutes)
            keepsRunningWhenIdle = previous.keepsRunningWhenIdle
            lastWatchdogTrigger = previous.lastWatchdogTrigger
            watch()
        }
        if provider != nil, !reconciled {
            reconciled = true
            Task { await self.reconcile() }
        }
        if let pod, agent == nil {
            agentToken = try readAgentToken("pod.\(pod.id)") ?? ""
            connectAgent(pod)
        }
        if keyChanged, hadRunningPod, hasRunningPod, provider != nil {
            Task { await self.refresh() }
        }
    }

    func readAgentToken(_ account: String) throws -> String? {
        try secrets.read(account)
    }

    func saveAgentToken(_ token: String, _ account: String) throws {
        try secrets.save(token, account: account)
    }

    /// Saving an empty value removes the secret (the `SecretStore` contract).
    func deleteAgentToken(_ account: String) throws {
        try secrets.save("", account: account)
    }

    /// Reads a pod's agent token from the Keychain; an unreadable token leaves the provider-level
    /// budget and idle stop working.
    func restoreAgentToken(podID: String) {
        agentToken = (try? readAgentToken("pod.\(podID)")) ?? ""
    }

    func persist() {
        captureRunProgress()
        if var saved, let pod {
            saved.pod = pod
            if !hasProductionReceipt { saved.trainer = trainer }
            saved.runID = runID
            saved.idleMinutes = idleMinutes
            saved.keepsRunningWhenIdle = keepsRunningWhenIdle
            saved.agentReadyAt = agentReadyAt
            saved.points = points
            saved.result = result
            if let run = runHistory.first(where: { $0.runID == runID }) {
                saved.run = run
            } else if saved.run?.runID != runID { saved.run = nil }
            saved.generation = generation
            saved.storage = storage ?? saved.storage
            if pod.isRunning, watchdogStateSettledRevision == agentStartRevision {
                saved.podWatchdogSelfStopArmed = podWatchdogProtectsOffline
            }
            saved.lastWatchdogTrigger = lastWatchdogTrigger
            self.saved = saved
            if let compute {
                do {
                    try compute.store.update { $0.training = saved }
                    compute.refreshAwake()
                    if !pod.mayBeBilling, saved.agentJob != nil { compute.jobsChanged() }
                    if pod.status == "EXITED" {
                        try compute.jobs.confirmStopped(podID: pod.id, temporaryOutputs: usesTemporaryStorage)
                    }
                } catch { failure = error.localizedDescription }
            } else if !demoMode, let data = try? JSONEncoder().encode(saved) {
                preferences.set(data, forKey: Self.activePodKey)
            }
        }
    }
}

extension GPUWorkspace {
    var resolution: Int {
        get { trainingResolutions.max() ?? modelTable.defaultRow.resolution.defaults.max() ?? 0 }
        set { trainingResolutions = [newValue] }
    }

    func noteActivity() {
        lastActivity = Date()
        if hasRunningPod, agentReadyAt != nil { watchdogNeedsIdleReset = true }
    }

    var prefersNoSavedStorage: Bool {
        !demoMode && preferences.bool(forKey: Self.noSavedStorageKey)
    }

    /// The person's storage choice, remembered across launches like the Settings volume ID.
    func chooseStorage(_ volumeID: String) {
        selectedVolume = volumeID
        if !demoMode {
            preferences.set(volumeID.isEmpty, forKey: Self.noSavedStorageKey)
            preferences.set(volumeID.isEmpty ? nil : volumeID, forKey: Self.chosenVolumeKey)
        }
        selectAvailableOffer()
    }

    /// The pod's control agent, as the provider exposes its port.
    var agentURL: URL? {
        guard !podImageRefused, let pod, let provider else { return nil }
        return provider.url(for: pod, port: PodPort.agent)
    }

    var tensorBoardURL: URL? {
        agentURL?.appendingPathComponent("tensorboard/")
    }

    var captionEndpoint: URL? {
        guard !podImageRefused, let pod, pod.isRunning, let provider else { return nil }
        return provider.url(for: pod, port: PodPort.inference).appendingPathComponent("v1")
    }

    var hasRunningPod: Bool {
        compute != nil ? pod?.mayBeBilling == true : pod?.isRunning == true
    }

    var isTraining: Bool {
        ["running", "stuck"].contains(trainingState)
    }

    /// The network volume mounted at /workspace on the current pod.
    var currentVolumeID: String {
        if let volume = saved?.volumeID, !volume.isEmpty { return volume }
        if let pod { return pod.volumeID ?? "pod:" + pod.id }
        return selectedVolume
    }

    // periphery:ignore - tests check the Mac stays awake with it
    /// Whether the Mac is being kept awake for the running pod.
    var keepsMacAwake: Bool {
        compute?.keepsMacAwake ?? sleepGuard.isHeld
    }
}
