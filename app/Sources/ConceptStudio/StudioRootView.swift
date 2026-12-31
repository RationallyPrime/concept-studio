import ConceptCore
import SwiftUI

struct StudioRootView: View {
    @Bindable var session: StudioSession
    @State private var reviewingTake: ShotReviewSelection?
    @State private var editDuration: String?
    @State private var showingDefinitions = false
    @State private var mediaViewer: MediaViewerSelection?

    var body: some View {
        Group {
            if !session.hasOpenFolder, ![.adapterLibrary, .compute].contains(session.workspace) {
                WelcomeView(session: session)
            } else {
                journey
            }
        }
        .disabled(reviewingTake != nil)
        .accessibilityHidden(reviewingTake != nil)
        .overlay {
            if let review = reviewingTake {
                TakeReview(
                    session: session, project: review.project, scene: review.scene, shot: review.shot,
                    takes: review.takes, selectedTakeID: review.selected, readOnly: review.readOnly,
                    openingRepair: review.openingRepair,
                    onClose: {
                        reviewingTake = nil
                        if case .production = session.workspace { session.openScene(
                            review.scene.id,
                            shotID: review.shot.id
                        ) }
                    },
                    onChoose: review.didChoose
                )
            }
        }
        .environment(\.openMediaViewer, OpenMediaViewer { item, items in
            mediaViewer = MediaViewerSelection(item: item, items: items)
        })
        .overlay {
            if let presented = mediaViewer {
                VStack(spacing: 0) {
                    MediaViewer(session: session, selection: Binding(
                        get: { mediaViewer ?? presented }, set: { mediaViewer = $0 }
                    )) {
                        mediaViewer = nil
                    }
                    ComputeWindowFooter(session: session, context: "Media viewer") { mediaViewer = nil }
                }
            }
        }
        .onChange(of: session.project?.directory) { _, _ in
            mediaViewer = nil
        }
        .onReceive(DistributedNotificationCenter.default().publisher(for: OutsideEdit.saved)) {
            session.followOutsideEdit($0)
        }
        .sheet(isPresented: $session.showingNewScene) { NewSceneSheet(session: session) }
        .alert("Locate adapter folder?", isPresented: Binding(
            get: { session.adapterToRelink != nil }, set: { if !$0 { session.adapterToRelink = nil } }
        ), presenting: session.adapterToRelink) { pending in
            Button("Cancel", role: .cancel) {}.keyboardShortcut(.defaultAction)
            Button("Locate folder…") {
                if let url = ProjectAccess.chooseFolder(prompt: "Relink adapter") { session.relinkAdapter(
                    pending.entry.id,
                    to: url, comparingCheckpoints: pending.comparingCheckpoints
                ) }
            }
        } message: { pending in
            Text("Choose the dataset folder for “\(pending.entry.name)” to reconnect its library entry.")
        }
        .tint(StudioStyle.accent)
        .frame(minWidth: 980, minHeight: 680)
        .background(WindowCloseGuard(session: session))
        .modifier(StudioSessionHooks(session: session))
        .modifier(StudioFailureAlert(session: session))
        .modifier(StudioPromptPresenter(session: session))
        .modifier(ComputeSwapAlert(compute: session.compute))
    }

    private var journey: some View {
        VStack(spacing: 0) {
            titleStrip
            HStack(spacing: 0) {
                StudioSidebar(session: session, editDuration: editDuration)
                VStack(spacing: 0) {
                    Group {
                        if !session.workspace.isTraining || [.review, .pods, .monitor].contains(session.step) {
                            screen
                        } else {
                            screen.padding(24)
                        }
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
                    .instantPrintGround()
                    if session.workspace.isOpenScene { Color.clear.frame(height: 64) }
                }
            }
            if !session.workspace.isOpenScene { Color.clear.frame(height: 64) }
        }
        .overlayPreferenceValue(ShotPrimaryAction.self, alignment: .bottom) { action in
            footer(action: action)
                .padding(.leading, session.workspace.isOpenScene ? StudioSidebar.sceneWidth : 0)
        }
        .onPreferenceChange(SceneDurationLabel.self) { editDuration = $0 }
        .ignoresSafeArea(.container, edges: .top)
        .onChange(of: session.step, initial: true) { _, step in
            if session.workspace.isTraining, let step, step.usesRentedComputer { session.prepareGPUStep() }
        }
        .onChange(of: session.workspace) { _, workspace in
            mediaViewer = nil
            reviewingTake = nil
            showingDefinitions = false
            if workspace.isTraining, session.step?.usesRentedComputer == true { session.prepareGPUStep() }
        }
    }

    private var titleStrip: some View {
        let definitionTerms = session.workspace.isTraining ? (session.step ?? .images).definitionTerms :
            session.workspace.isShots ? StudioContextHelp.shotsTerms : []
        return HStack(spacing: 16) {
            Text("ConceptStudio").font(.system(size: 14, weight: .bold)).foregroundStyle(InstantPrint.frameText)
                .padding(.leading, 78)
                .frame(width: session.workspace.isOpenScene ? StudioSidebar.sceneWidth - 16 : nil, alignment: .leading)
            if session.workspace.isTraining {
                Text((session.step ?? .images).explanation)
                    .font(.system(size: 13)).foregroundStyle(InstantPrint.frameMuted)
                    .lineLimit(1).truncationMode(.tail)
            }
            if trailingBreadcrumb { Spacer(minLength: 0) }
            Text(breadcrumb).font(.system(size: 13)).foregroundStyle(InstantPrint.frameMuted)
                .lineLimit(1).truncationMode(.middle).layoutPriority(1)
            if !trailingBreadcrumb { Spacer(minLength: 0) }
            if session.workspace.isOpenScene { ShowInScriptButton(session: session) }
            if case .sceneShots = session.workspace, session.sceneShots?.currentShot != nil, !session.editingBlockout {
                HStack(spacing: 4) {
                    Toggle("Advanced", isOn: $session.advancedUser)
                        .accessibilityLabel("Advanced")
                        .toggleStyle(.switch).controlSize(.small)
                    ShotInfo(ShotStepHelp.advanced)
                }
                .foregroundStyle(InstantPrint.frameItem)
            }
            if !definitionTerms.isEmpty {
                Button("Definitions", systemImage: "questionmark.circle") { showingDefinitions = true }
                    .buttonStyle(.plain).font(.system(size: 13)).foregroundStyle(InstantPrint.frameItem)
                    .help("Definitions of the terms on this screen")
                    .popover(isPresented: $showingDefinitions, arrowEdge: .bottom) {
                        StudioDefinitionsList(terms: definitionTerms)
                    }
                    .padding(.trailing, 6)
            }
            if session.demoMode { DemoBadge() }
        }
        .padding(.horizontal, 16)
        .frame(height: 38)
        .background(InstantPrint.frame)
        .contentShape(Rectangle()).gesture(WindowDragGesture())
    }

    private var trailingBreadcrumb: Bool {
        switch session.workspace {
        case .training, .adapter, .adapterLibrary, .sceneEdit, .castWorld, .screenplay: true
        default: false
        }
    }

    private var breadcrumb: String {
        let project = session.production?.name
        let scene = session.sceneShots?.currentScene?.name
        switch session.workspace {
        case .training, .adapter, .adapterLibrary: return "Adapter library · usable in every project"
        case .compute: return session.demoMode ? "Demo GPU" : "Compute · shared by every project"
        case .sceneShots:
            let shot = session.sceneShots?.currentShot
            let step = session.editingBlockout || shot == nil ? nil : session.shotStep.title
            return [project, scene, shot?.name, step].compactMap(\.self).joined(separator: " › ")
        case .sceneEdit: return [project, scene].compactMap(\.self).joined(separator: " › ")
        case .production: return project ?? "Production"
        case .castWorld: return [project, "Cast & World"].compactMap(\.self).joined(separator: " › ")
        case .screenplay: return [project, "Screenplay"].compactMap(\.self).joined(separator: " › ")
        case .cockpit: return "Cockpit"
        case .shots: return "Adapter folder › Shots"
        }
    }

    private var progress: String? {
        if session.workspace == .compute {
            if session.demoMode { return nil }
            let waiting = session.compute.jobs.records.count { $0.state == .waiting }
            let jobs = waiting == 1 ? "1 job waiting" : "\(waiting) jobs waiting"
            let receipt = session.compute.presentation(at: .now)
            return receipt.podID == nil ? jobs : "1 pod · " + jobs
        }
        if session.workspace.isProduction, let project = session.production {
            return project.membershipLabel
        }
        guard let project = session.project else { return nil }
        if session.workspace == .shots {
            let count = session.shots?.document.scenes.count ?? 0
            return count == 1 ? "1 scene" : "\(count) scenes"
        }
        guard session.workspace.isTraining else { return nil }
        let count = project.images.count
        switch session.step ?? .images {
        case .images:
            return "\(count) samples"
        case .concepts:
            let concepts = project.job.concepts.count
            return concepts == 1 ? "1 concept" : "\(concepts) concepts"
        case .mapping:
            return "\(count - session.unmappedCount) of \(count) confirmed"
        case .captioning:
            return "\(project.images.count(where: { !$0.caption.isEmpty })) of \(count) captioned"
        case .review:
            return "\(project.images.filter(\.isFinal).count) of \(count) final"
        case .publish:
            return "\(session.publishingImages.count) samples to publish"
        case .pods:
            return session.gpu.computerStatus
        case .training, .monitor:
            return "Training: \(session.gpu.trainingStatus.lowercased())"
        }
    }

    private var projectTitle: String {
        if session.workspace == .compute { return "Compute" }
        if session.workspace.isTraining,
           let trigger = session.project?.job.concepts.first?.trigger { return "\(trigger) adapter" }
        if session.workspace.isProduction, let production = session.production { return production.name }
        if session.workspace == .adapterLibrary { return "Adapter library" }
        return session.project?.directory.lastPathComponent ?? "Project"
    }

    private func footer(action: ShotPrimaryAction.Action?) -> some View {
        HStack(spacing: 0) {
            Text(action?.context ?? projectTitle).font(.system(size: 15, weight: .bold))
                .foregroundStyle(InstantPrint.frameText)
                .lineLimit(1).help(session.planningDirectory?.path ?? projectTitle)
            if let progress = action?.detail ?? progress {
                Rectangle().fill(InstantPrint.frameRule).frame(width: 1, height: 24).padding(.horizontal, 14)
                Text(progress).lineLimit(1).truncationMode(.tail).font(.system(size: 14))
                    .foregroundStyle(InstantPrint.frameItem).monospacedDigit()
            }
            if !session.message.isEmpty || session.busy {
                HStack(spacing: 10) {
                    if session.busy { ProgressView().controlSize(.small).tint(InstantPrint.frameText) }
                    Text(session.message).font(.system(size: 13.5)).foregroundStyle(InstantPrint.frameMuted)
                        .lineLimit(2).textSelection(.enabled)
                    if session.busy {
                        Button("Cancel") { session.cancel() }.buttonStyle(.plain)
                            .foregroundStyle(InstantPrint.frameText).font(.system(size: 13.5, weight: .semibold))
                    }
                }
                .padding(.leading, 28)
            }
            Spacer(minLength: 12)
            ComputeFooterLine(session: session)
            ComputeStopButton(session: session)
            if let action { ShotFooterButton(action: action).padding(.leading, 16) }
            if session.workspace.isTraining, session.step != .concepts, let following = session.nextStep {
                Button { session.goForward() } label: {
                    HStack(spacing: 10) {
                        Text("Next: \(following.title)")
                        Image(systemName: "arrow.right").font(.system(size: 14, weight: .semibold))
                    }
                }
                .buttonStyle(PrintButtonStyle(kind: .primary)).fixedSize().padding(.leading, 16)
                .help("⌘]")
            }
        }
        .padding(.leading, 27).padding(.trailing, 17)
        .frame(height: 64)
        .background(InstantPrint.frame)
    }

    @ViewBuilder private var screen: some View {
        switch session.workspace {
        case .cockpit:
            if let cockpit = session.cockpit {
                H3CockpitView(session: session, run: cockpit)
            } else {
                ContentUnavailableView(
                    "Cockpit needs a production project",
                    systemImage: "movieclapper",
                    description: Text("Open or create a project to render on a ComfyUI pod.")
                )
            }
        case .production: ProductionHome(session: session, review: { reviewingTake = $0 }).id(session.production?.id)
        case .castWorld: CastWorldView(session: session).id(session.production?.id)
        case .screenplay: ScreenplayView(session: session).id(session.production?.id)
        case .sceneEdit: ProductionEditView(session: session)
        case .sceneShots:
            ProductionShotWorkspace(session: session) { reviewingTake = $0 }
                .id(session.selectedSceneID)
        case .compute: ComputeView(session: session)
        case .adapterLibrary: AdapterLibraryView(session: session)
        case .shots: ShotsWorkspaceView(session: session)
        case .training, .adapter:
            trainingScreen.onChange(of: TrainingScreenVisit(session: session), initial: true) { _, visit in
                guard let visit else { return }
                let row = ModelTable.shared.row(modelRef: session.gpu.baseModel)
                session.telemetry.record(.trainingStep(visit.step, model: TelemetryModel(row: row)))
            }
        }
    }

    @ViewBuilder private var trainingScreen: some View {
        switch session.step ?? .images {
        case .images: ImagesView(session: session)
        case .concepts: ConceptsView(session: session)
        case .mapping: MappingView(session: session)
        case .captioning: CaptioningView(session: session)
        case .review: ReviewView(session: session)
        case .publish: PublishView(session: session)
        case .pods, .monitor:
            ComputeView(session: session, trainingStep: session.step)
        case .training:
            GPUJourneyView(session: session, step: .training, showsSpendControls: false)
        }
    }
}

/// The directory distinguishes two consecutive projects opened to the same step. It stays in the view.
private struct TrainingScreenVisit: Equatable {
    let directory: URL
    let step: StudioStep

    @MainActor init?(session: StudioSession) {
        guard let project = session.project else { return nil }
        directory = project.directory
        step = session.step ?? .images
    }
}

extension StudioStep {
    var usesRentedComputer: Bool {
        [.pods, .training, .monitor].contains(self)
    }
}

extension StudioSession {
    /// Reads the RunPod and Hub keys from the Keychain once per GPU workspace (Settings re-reads after a key
    /// changes); later visits only refresh the project-derived training defaults.
    func prepareGPUStep() {
        guard step == .pods || project?.job.concepts.isEmpty != true else {
            step = .concepts
            errorMessage = "Add a concept before opening GPU training controls."
            return
        }
        guard gpuKeysLoadedFor !== gpu else {
            updateTrainingProjectDefaults()
            return
        }
        configureGPU()
        gpuKeysLoadedFor = gpu
    }
}

private struct TrainingDestination: Equatable {
    let workspace: ObjectIdentifier
    let folder: URL?

    @MainActor init(_ session: StudioSession) {
        workspace = ObjectIdentifier(session.gpu)
        folder = session.demoMode ? nil : session.project?.directory
    }
}

struct StudioFailureAlert: ViewModifier {
    @Bindable var session: StudioSession
    @Environment(\.openURL) private var openURL

    func body(content: Content) -> some View {
        content.alert(
            session.chatGPTUsageLimitReached ? "ChatGPT usage limit reached" : "Could not complete the operation",
            isPresented: Binding(
                get: { session.errorMessage != nil },
                set: { if !$0 { session.errorMessage = nil; session.chatGPTUsageLimitReached = false } }
            )
        ) {
            if session.chatGPTUsageLimitReached {
                Button("Manage usage") { openURL(StudioSession.chatGPTUsageURL) }
                    .keyboardShortcut(.defaultAction)
                Button("Close", role: .cancel) { session.errorMessage = nil }
            } else {
                Button("OK") { session.errorMessage = nil }
            }
        } message: { Text(session.errorMessage ?? "") }
    }
}

struct StudioSessionHooks: ViewModifier {
    @Bindable var session: StudioSession

    func body(content: Content) -> some View {
        content
            .onChange(of: TrainingDestination(session), initial: true) { old, destination in
                // A reopened project may hold photos edited outside the app under the same names.
                if old.folder != destination.folder { PhotoThumbnails.removeAll() }
            }
            .onChange(of: session.gpu.failure) { _, failure in
                guard let failure else { return }
                session.gpu.failure = nil
                if session.errorMessage == nil { session.errorMessage = failure }
            }
    }
}
