import ConceptCore
import Foundation
import Observation

struct CaptionDraft: Equatable {
    var text: String
    var isFinal: Bool
}

struct MappingSnapshot: Equatable {
    let sampleID: String
    let mapping: Job.Mapping?
}

struct MappingUndo: Equatable {
    let snapshots: [MappingSnapshot]
}

enum StudioConfirmation: Equatable {
    case discardCaptionDrafts(count: Int)
    case stopAndClose(podRunning: Bool)

    var title: String {
        switch self {
        case .discardCaptionDrafts: "Discard unsaved caption edits?"
        case let .stopAndClose(podRunning):
            podRunning ? "Stop the cloud GPU before closing?" : "Cancel the current work?"
        }
    }

    var message: String {
        switch self {
        case let .discardCaptionDrafts(count):
            "\(count) unsaved caption edits will be discarded. "
                + "Save those captions on Review to keep them. Saved captions are unchanged."
        case let .stopAndClose(podRunning):
            podRunning
                ? "The cloud GPU is still running and costing money. Closing will cancel local work and stop it. "
                + "If the stop cannot be confirmed, this project will stay open."
                : "Completed captions are saved. Work still in progress will be cancelled before the project closes."
        }
    }

    var confirmTitle: String {
        switch self {
        case .discardCaptionDrafts: "Discard edits"
        case .stopAndClose: "Stop and close"
        }
    }

    var cancelTitle: String {
        switch self {
        case .discardCaptionDrafts: "Keep editing"
        case .stopAndClose: "Keep open"
        }
    }

    var isDestructive: Bool {
        true
    }
}

/// Two independent work slots. `run` holds long work (caption runs, imports, publishing, opening a
/// project, model requests); `edit` holds short saves the user makes while reviewing, so Review and
/// Concepts stay usable while a run is in progress.
enum WorkGate {
    case run, edit
}

@MainActor @Observable
final class StudioSession {
    var project: StudioProject? {
        didSet {
            if oldValue?.directory != project?.directory {
                cockpit?.detach()
                cockpit = nil
                recaptionBackups = [:]
            }
            if oldValue?.directory != project?.directory || oldValue?.job.concepts != project?.job.concepts {
                invalidateFaceRecognition(referencesChanged: true)
            } else if oldValue?.allMedia.map(\.url) != project?.allMedia.map(\.url) {
                invalidateFaceRecognition()
            }
            if step == .mapping, project?.job.requiresLocatorMapping == false { step = .captioning }
            if project?.job.concepts.isEmpty == true, step != .images, step != .concepts, step != .pods {
                step = .concepts
            }
        }
    }

    /// Advanced shows these. Work already under way keeps its controls after Advanced is turned off.
    var showsCockpit: Bool {
        advancedUser || cockpit != nil
            || project.flatMap { try? CockpitReceipt.read(in: $0.directory)?.isPending } == true
    }

    var showsCaptioningPod: Bool {
        advancedUser || usingPodCaptioner || gpu.rentsCaptionServer
    }

    var advancedUser = false {
        didSet { preferences.set(advancedUser, forKey: "ConceptStudio.advancedUser") }
    }

    var voiceCastingAvailability = VoiceCastingAvailability.enabled {
        didSet { preferences.set(voiceCastingAvailability.rawValue, forKey: VoiceCastingAvailability.preferenceKey) }
    }

    var showsVoiceCasting: Bool {
        voiceCastingAvailability.isVisible(advancedUser: advancedUser)
    }

    var demoMode = false
    var workspace = StudioWorkspace.training
    let compute: ComputeService
    var cockpit: H3CockpitRun? {
        didSet {
            cockpit?.computeJobs = compute.jobs
            cockpit?.managedRental = compute.rental
        }
    }

    var cockpitPodRental: CockpitPodRental? {
        get { compute.rental }
        set {
            if let newValue {
                compute.replaceRender(newValue)
                cockpit?.managedRental = newValue
            }
        }
    }

    var production: ProductionProject? {
        didSet {
            guard let production, production.id == oldValue?.id else {
                sceneStores.removeAll()
                filmUndo = production.map { FilmUndo(session: self, film: $0.directory) }
                conflict = nil
                stillDraft = StillDraft()
                sceneShots = nil
                screenplay.open(production)
                return
            }
            let sceneIDs = Set(production.scenes.map(\.id))
            sceneStores = sceneStores.filter { sceneIDs.contains($0.key) }
            if let selectedSceneID, !sceneIDs.contains(selectedSceneID) { sceneShots = nil }
        }
    }

    let screenplay = ScreenplayDesk()
    var showRenderQuote = false
    var castSelection: UUID?
    var stillDraft = StillDraft()
    var productionAccess: URL?
    let adapterLibrary: AdapterLibrary
    let worldLibrary: WorldLibrary
    var adapterID: UUID?
    var adapterToRelink: (entry: AdapterLibrary.Entry, comparingCheckpoints: Bool)?
    let filmAccounts = FilmAccounts()
    /// The session owns it, so closing the setup sheet for the emailed code loses nothing.
    let runPodSignIn = RunPodSignIn()
    var showingNewScene = false
    var adapterShots: ShotsStore?
    /// Counts the times the open film was read again because its files changed without the page in front: by Undo, by
    /// Terminal or by a connected AI app.
    var outsideEdits = 0
    var filmUndo: FilmUndo?
    /// Words that weren't saved because newer ones were there first.
    var conflict: WordsConflict?
    @ObservationIgnored var sceneStores: [String: ShotsStore] = [:]
    var shotStep = ShotStep.setup
    var editingBlockout = false
    var sceneShots: ShotsStore?
    var selectedSceneID: String? {
        sceneShots?.currentSceneID
    }

    var shots: ShotsStore? {
        get { workspace.isProduction ? sceneShots : adapterShots }
        set {
            if workspace.isProduction { sceneShots = newValue } else { adapterShots = newValue }
        }
    }

    var planningDirectory: URL? {
        workspace.isProduction ? production?.directory : project?.directory
    }

    var hasOpenFolder: Bool {
        production != nil || project != nil
    }

    var step: StudioStep? = .images {
        didSet {
            if step != oldValue, !busy, !editing { message = "" }
            if step != oldValue, let step, let adapterID {
                do {
                    try adapterLibrary.saveStep(step, for: adapterID)
                } catch { errorMessage = Self.describe(error) }
            }
        }
    }

    var selectedImageID: String?
    var message = ""
    var errorMessage: String?
    var busy = false
    var editing = false
    var completed = 0
    var partialCaptions: [String: String] = [:]
    var task: Task<Void, Never>?
    @ObservationIgnored var taskUsesPod = true
    var editTask: Task<Void, Never>?
    @ObservationIgnored var runTitle = ""
    @ObservationIgnored var editTitle = ""
    var runPendingIDs: Set<String> = []
    var scenario: DemoScenario = .success
    var analyses: [String: ImageAnalysis] = [:]
    var analyzing = false
    @ObservationIgnored var analysisTask: Task<Void, Never>?
    @ObservationIgnored var analysisGeneration = 0
    @ObservationIgnored var activePublishID: UUID?
    var datasetAdvice = ""
    var mappingProposals: [String: Job.Mapping] {
        get { projectState.mappingSuggestions.mapValues { Job.Mapping($0.sorted { $0.key < $1.key }.map { (
            $0.key,
            $0.value
        ) }) } }
        set {
            updateProjectState {
                $0.mappingSuggestions = newValue.mapValues { Dictionary(uniqueKeysWithValues: $0.map { (
                    $0.key,
                    $0.value
                ) }) }
            }
        }
    }

    var mappingDescriptions: [String: String] {
        get { projectState.mappingDescriptions }
        set { updateProjectState { $0.mappingDescriptions = newValue } }
    }

    var faceRecognitionResults: [String: FaceRecognitionResult] = [:]
    var faceReferenceWarnings: [String: [String]] = [:]
    let faceRecognizer = SFaceRecognizer()
    @ObservationIgnored var faceRecognitionGeneration = 0
    @ObservationIgnored var referenceWarningTask: Task<Void, Never>?
    var mappingReviewExceptions: [String] = []
    var referenceRevision = 0
    var mappingBatchSize = 9
    var mappingUndo: [MappingUndo] = []
    var comparison = ""
    var captionDrafts: [String: CaptionDraft] = [:]
    /// The version of the saved caption that each draft was written over.
    @ObservationIgnored private var captionBases: [String: String] = [:]
    var recaptionBackups: [String: CaptionDraft] = [:]
    var usingPodCaptioner = false
    var startupRestored = false
    var recentPaths: [String] = []
    var endpointKind = ""
    var captionModel = CaptionModel() {
        didSet { followSelfHostedModel() }
    }

    var criticKind = ""
    var criticModel = ""
    var rewriteShortShotPrompts: Bool {
        didSet { preferences.set(rewriteShortShotPrompts, forKey: "rewriteShortShotPrompts") }
    }

    /// Which model each job uses and what the models can do. See StudioModelChoices.swift.
    var modelSetup: ModelSetup

    var openAIUsesChatGPT = false
    var chatGPT: ChatGPTAccounts
    var openRouter: OpenRouterConnection
    var huggingFace: HuggingFaceConnection
    var showChatGPTPlanNotice = false
    @ObservationIgnored var chatGPTWorkGeneration = 0
    var useCritic = false
    var modelThinking = ThinkingLevel.none
    var criticThinking = ThinkingLevel.none
    var concurrency = 4
    var outputMode = OutputMode.native
    var providerModelChoices: [ProviderModelCacheKey: [ProviderModelChoice]] = [:]
    var providerCredentialRevision = 0
    var customBaseURL = ""
    var requestBaseURL = ""
    var criticRequestBaseURL = ""
    var projectState = ProjectAppState()
    var podImageName: String {
        ""
    }

    var sshPublicKey = ""
    var volumeID = ""
    var projectAccess: URL?
    var gpu: GPUWorkspace {
        didSet {
            gpu.telemetry = telemetry
            if !gpu.demoMode { compute.attachTraining(gpu) }
            followSelfHostedModel()
        }
    }

    let telemetry: StudioTelemetry
    let inspector = VisionInspector()
    let preferences: UserDefaults
    let secrets: any SecretStore
    let demoDirectory: URL

    init(
        preferences: UserDefaults,
        chatGPT: ChatGPTAccounts? = nil,
        openRouter: OpenRouterConnection? = nil,
        huggingFace: HuggingFaceConnection? = nil,
        secrets: any SecretStore,
        demoDirectory: URL = DemoProject.defaultDirectory,
        adapterLibrary: AdapterLibrary = AdapterLibrary(),
        worldLibrary: WorldLibrary? = nil,
        computeURL: URL,
        telemetry: StudioTelemetry = .shared
    ) {
        self.telemetry = telemetry
        self.preferences = preferences
        rewriteShortShotPrompts = preferences.object(forKey: "rewriteShortShotPrompts") as? Bool ?? true
        modelSetup = ModelSetup(preferences: preferences)
        advancedUser = preferences.bool(forKey: "ConceptStudio.advancedUser")
        voiceCastingAvailability = VoiceCastingAvailability.load(from: preferences)
        self.secrets = secrets
        self.demoDirectory = demoDirectory
        self.adapterLibrary = adapterLibrary
        self.worldLibrary = worldLibrary
            ?? WorldLibrary(root: computeURL.deletingLastPathComponent().appendingPathComponent("Worlds"))
        self.chatGPT = chatGPT ?? ChatGPTAccounts(preferences: preferences, secrets: secrets)
        self.openRouter = openRouter ?? OpenRouterConnection(secrets: secrets)
        self.huggingFace = huggingFace ?? HuggingFaceConnection(secrets: secrets)
        let workspace = Self.makeGPUWorkspace(demoMode: false, preferences: preferences, secrets: secrets)
        workspace.telemetry = telemetry
        gpu = workspace
        let store = ComputeStore(preferences: preferences, url: computeURL)
        let rental = CockpitPodRental(
            preferences: preferences,
            credentials: { try secrets.read("runpod") ?? "" },
            transport: workspace.transport
        )
        compute = ComputeService(gpu: workspace, rental: rental, store: store)
        compute.jobs.ready = { [weak self] in Task { @MainActor in self?.dispatchReadyComputeJob() } }
        do { try adapterLibrary.load() } catch { errorMessage = Self.describe(error) }
        recentPaths = recents.paths
        loadSavedChoices()
    }

    static func makeGPUWorkspace(demoMode: Bool, preferences: UserDefaults, secrets: any SecretStore) -> GPUWorkspace {
        GPUWorkspace(demoMode: demoMode, preferences: preferences, secrets: secrets)
    }

    func makeGPUWorkspace(demoMode: Bool) -> GPUWorkspace {
        Self.makeGPUWorkspace(demoMode: demoMode, preferences: preferences, secrets: secrets)
    }

    var recents: RecentProjects {
        RecentProjects(preferences: preferences)
    }

    var selectedImage: ProjectImage? {
        project?.images.first { $0.id == selectedImageID }
    }

    // MARK: Caption drafts

    func captionDraft(for image: ProjectImage) -> CaptionDraft {
        captionDrafts[image.id] ?? CaptionDraft(text: image.caption, isFinal: image.isFinal)
    }

    func setCaptionDraft(_ draft: CaptionDraft, for id: String) {
        guard let image = project?.images.first(where: { $0.id == id }) else { return }
        let saved = CaptionDraft(text: image.caption, isFinal: image.isFinal)
        if draft != saved { recaptionBackups[id] = nil }
        if captionDrafts[id] == nil { captionBases[id] = image.savedCaption.version }
        captionDrafts[id] = draft == saved ? nil : draft
    }

    func captionBasis(for id: String) -> String? {
        captionDrafts[id].flatMap { _ in captionBases[id] }
    }

    /// The saved caption is newer than the draft was written over. The draft stays until the person has chosen.
    func show(_ refused: CaptionConflict, draft: CaptionDraft) {
        let id = refused.id, saved = refused.current
        project?.applySavedCaption(id: id, text: saved.text, final: saved.isFinal)
        captionBases[id] = saved.version
        guard draft.text != saved.text else {
            captionDrafts[id] = nil
            if draft.isFinal != saved.isFinal { saveCaption(id: id, text: draft.text, final: draft.isFinal) }
            return
        }
        captionDrafts[id] = draft
        conflict = WordsConflict(
            title: id, saved: saved.text, mine: draft.text,
            keepSaved: { [weak self] in self?.captionDrafts[id] = nil },
            keepMine: { [weak self] in self?.saveCaption(id: id, text: draft.text, final: draft.isFinal) }
        )
    }

    func discardCaptionDraft(for image: ProjectImage) {
        captionDrafts[image.id] = nil
    }

    func invalidateMediaDraft(id: String) {
        invalidateFaceRecognition()
        captionDrafts[id] = nil
        recaptionBackups[id] = nil
        mappingProposals[id] = nil
        invalidateMappingUndo()
        comparison = ""
    }

    func invalidateMappingUndo() {
        mappingUndo = []
    }

    func hasUnsavedCaption(for image: ProjectImage) -> Bool {
        captionDraft(for: image) != CaptionDraft(text: image.caption, isFinal: image.isFinal)
    }

    var unsavedCaptionCount: Int {
        project?.allMedia.count(where: { hasUnsavedCaption(for: $0) }) ?? 0
    }

    var captionDiscardWarning: String? {
        guard unsavedCaptionCount > 0 else { return nil }
        return StudioConfirmation.discardCaptionDrafts(count: unsavedCaptionCount).message
    }

    var needsCloseConfirmation: Bool {
        unsavedCaptionCount > 0 || busy || editing || chatGPT.isBusy || openRouter.isBusy || huggingFace.isBusy
            || (!demoMode && compute.hasServerlessWork)
            || gpu.hasRunningPod || gpu.isBusy || compute.hasRecoveryWork || compute.isStarting || cockpitPodRental?
            .mayBeBilling == true
    }

    func clearSavedCaptionDraft(_ draft: CaptionDraft, for id: String) {
        // A later edit must survive completion of an earlier save.
        if captionDrafts[id] == draft { captionDrafts[id] = nil }
        recaptionBackups[id] = nil
    }

    // MARK: Work gates

    @discardableResult
    func perform(
        _ title: String,
        gate: WorkGate = .run,
        reporting: TelemetryOperation = .studioWork,
        usesPod: Bool = true,
        operation: @escaping @MainActor () async throws -> Void
    ) -> Bool {
        switch gate {
        case .run:
            guard !busy else { refuse(title, waitingFor: runTitle); return false }
            busy = true
            taskUsesPod = usesPod
            runTitle = title
            completed = 0
        case .edit:
            guard !editing else { refuse(title, waitingFor: editTitle); return false }
            editing = true
            editTitle = title
        }
        message = title
        errorMessage = nil
        let originatingStep = step
        // Following a serverless take must not hold off the idle stop of a training GPU.
        let activityWorkspace = usesPod ? gpu : nil
        let work = Task {
            activityWorkspace?.beginAppWork()
            defer {
                activityWorkspace?.endAppWork()
                switch gate {
                case .run: busy = false; task = nil; taskUsesPod = true
                case .edit: editing = false; editTask = nil
                }
                // Keep active progress visible across navigation, but do not leave its result
                // underneath a different step when the operation settles.
                if busy || editing {
                    message = busy ? runTitle : editTitle
                } else if step != originatingStep {
                    message = ""
                }
            }
            do {
                try await operation()
                if Task.isCancelled { message = "Cancelled. Your completed work is saved." }
            } catch is CancellationError {
                message = "Cancelled. Your completed work is saved."
            } catch {
                if Task.isCancelled {
                    message = "Cancelled. Your completed work is saved."
                } else {
                    message = ""
                    telemetry.record(.operationFailed(operation: reporting, error: TelemetryErrorKind(error)))
                    DevTrace.shared.failure(reporting.rawValue, error)
                    errorMessage = Self.describe(error)
                }
            }
        }
        switch gate {
        case .run: task = work
        case .edit: editTask = work
        }
        return true
    }

    private func refuse(_ title: String, waitingFor current: String) {
        errorMessage = "“\(Self.plain(title))” did not start because “\(Self.plain(current))” is still in progress. "
            + "Wait for it to finish, or choose Cancel and try again."
    }

    private static func plain(_ title: String) -> String {
        title.trimmingCharacters(in: CharacterSet(charactersIn: "…. "))
    }

    func cancel() {
        activePublishID = nil
        task?.cancel()
    }

    // MARK: - Lane ui stored state (added 2026-10-11; owned by the view layer, see AppLifetime.swift)

    var pendingPrompt: StudioPrompt?
    /// Set once the user has answered the quit confirmation, so the second terminate pass does not ask again.
    var quitDecision: StudioCloseDecision?
    /// Quit was pressed on the first-launch sheet. The sheet steps aside so the quit can ask about running
    /// work in the window, and comes back if the app stays open.
    var leavingFirstLaunch = false
    @ObservationIgnored var windowQuitApproval: StudioWindowQuitApproval?
    @ObservationIgnored weak var gpuKeysLoadedFor: GPUWorkspace?
    var reviewSelection: Set<String> = []
    var monitorTab = MonitorTab.progress

    // MARK: - End lane ui stored state
}
