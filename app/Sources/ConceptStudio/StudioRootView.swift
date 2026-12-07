import ConceptCore
import SwiftUI

struct StudioRootView: View {
    @Bindable var session: StudioSession
    @State private var reviewingTake: ShotReviewSelection?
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
                    takes: review.takes, selectedTakeID: review.selected, onClose: { reviewingTake = nil },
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
        .sheet(isPresented: $session.showingNewScene) { NewSceneSheet(session: session) }
        .alert("Locate adapter folder?", isPresented: Binding(
            get: { session.adapterToRelink != nil }, set: { if !$0 { session.adapterToRelink = nil } }
        ), presenting: session.adapterToRelink) { entry in
            Button("Cancel", role: .cancel) {}.keyboardShortcut(.defaultAction)
            Button("Locate folder…") {
                if let url = ProjectAccess.chooseFolder(prompt: "Relink adapter") { session.relinkAdapter(
                    entry.id,
                    to: url
                ) }
            }
        } message: { entry in
            Text("Choose the dataset folder for “\(entry.name)” to reconnect its library entry.")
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
            HStack(spacing: 0) {
                StudioSidebar(session: session)
                VStack(spacing: 0) {
                    titleStrip
                    Group {
                        if !session.workspace.isTraining || [.review, .pods, .monitor].contains(session.step) {
                            screen
                        } else {
                            screen.padding(24)
                        }
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
                    .background(InstantPrint.ground)
                }
            }
            footer
        }
        .overlayPreferenceValue(ShotPrimaryAction.self, alignment: .bottomTrailing) { action in
            if let action {
                ShotFooterButton(action: action).padding(.trailing, 17).frame(height: 64)
            }
        }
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
        let step = session.step ?? .images
        let title: String
        let explanation: String
        let definitionTerms: [StudioTerm]
        switch session.workspace {
        case .training, .adapter:
            (title, explanation, definitionTerms) = (step.title, step.explanation, step.definitionTerms)
        case .production:
            (title, explanation, definitionTerms) = ("Production", "Pick up where you left off.", [])
        case .castWorld:
            (title, explanation, definitionTerms) = ("Cast & World", "Shared by every scene in this production.", [])
        case .sceneEdit:
            (title, explanation, definitionTerms) = ("Edit", session.sceneShots?.currentScene?.name ?? "", [])
        case .compute:
            (title, explanation, definitionTerms) = ("Compute", "Every project", [])
        case .adapterLibrary:
            (title, explanation, definitionTerms) = ("Adapter library", "Open a training journey.", [])
        case .cockpit:
            (title, explanation, definitionTerms) = ("Cockpit", "Render an H3 take on your ComfyUI pod.", [])
        case .references:
            (title, explanation, definitionTerms) = ("References", "Build and organize references for Shots.", [])
        case .shots, .sceneShots:
            (title, explanation, definitionTerms) = (
                "Shots",
                "Plan the scene and frame its shot.",
                StudioContextHelp.shotsTerms
            )
        }
        return HStack(spacing: 10) {
            Menu {
                Button("Open folder…") {
                    if let url = ProjectAccess.chooseFolder(prompt: "Open project") { session.openProject(url: url) }
                }
                Button("New production…") {
                    if let url = ProjectAccess.chooseNewProject(name: "Untitled Production", kind: .production) {
                        session.createProduction(at: url)
                    }
                }
                ForEach(session.recentPaths, id: \.self) { path in
                    Button(RecentProjects.menuLabel(path, among: session.recentPaths)) { session.openRecent(path) }
                }
            } label: { Text(projectTitle).lineLimit(1) }
                .menuStyle(.borderlessButton).frame(maxWidth: 180).foregroundStyle(InstantPrint.frameText)
                .environment(\.colorScheme, .dark)
                .accessibilityLabel("Switch project, \(projectTitle)")
            Text(title).font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(InstantPrint.frameText)
                .accessibilityAddTraits(.isHeader)
            Text(explanation)
                .font(.system(size: 13.5)).foregroundStyle(InstantPrint.frameMuted)
                .lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 0)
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

    private var progress: String? {
        if session.workspace == .compute {
            let waiting = session.compute.jobs.records.count { $0.state == .waiting }
            return waiting == 1 ? "1 job waiting" : "\(waiting) jobs waiting"
        }
        if session.workspace.isProduction {
            if let scene = session.sceneShots?.currentScene { return "\(scene.name) · \(scene.shots.count) shots" }
            return session.production.map { "\($0.scenes.count) scenes" }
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
        if session.workspace == .compute {
            return session.production?.name ?? session.project?.directory.lastPathComponent ?? "Projects"
        }
        if session.workspace.isProduction, let production = session.production { return production.name }
        if session.workspace == .adapterLibrary { return "Adapter library" }
        if session.demoMode, let trigger = session.project?.job.concepts.first?.trigger { return "\(trigger) portrait" }
        return session.project?.directory.lastPathComponent ?? "Project"
    }

    private var footer: some View {
        HStack(spacing: 0) {
            Text(session.workspace == .compute ? "Compute" : projectTitle).font(.system(size: 17, weight: .semibold))
                .foregroundStyle(InstantPrint.frameText)
                .lineLimit(1).help(session.planningDirectory?.path ?? projectTitle)
            if let progress {
                Rectangle().fill(InstantPrint.frameRule).frame(width: 1, height: 34).padding(.horizontal, 22)
                Text(progress).font(.system(size: 16)).foregroundStyle(InstantPrint.frameItem).monospacedDigit()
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
            switch session.workspace {
            case .sceneShots, .sceneEdit: Color.clear.frame(width: ShotPrimaryAction.width, height: 1)
            default: EmptyView()
            }
            if case .production = session.workspace {
                let resume = session.selectedSceneID ?? session.production?.scenes.first?.id
                Button(resume == nil ? "Start a scene" : "Resume Shots") {
                    if let id = resume {
                        session.openScene(id)
                    } else { session.showingNewScene = true }
                }.buttonStyle(PrintButtonStyle(kind: .primary)).keyboardShortcut(.return, modifiers: .command)
                    .frame(width: ShotPrimaryAction.width)
            }
            if session.workspace.isTraining, session.step != .concepts, let following = session.nextStep {
                Button { session.goForward() } label: {
                    HStack(spacing: 10) {
                        Text("Next: \(following.title)")
                        Image(systemName: "arrow.right").font(.system(size: 14, weight: .semibold))
                    }
                }
                .buttonStyle(PrintButtonStyle(kind: .secondary)).frame(width: 156, height: 42)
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
        case .production: ProductionHome(session: session)
        case .castWorld: CastWorldView(session: session).id(session.production?.id)
        case .sceneEdit: ProductionEditView(session: session)
        case .sceneShots:
            ProductionShotWorkspace(session: session) { reviewingTake = $0 }
                .id(session.selectedSceneID)
        case .compute: ComputeView(session: session)
        case .adapterLibrary: AdapterLibraryView(session: session)
        case .references: ReferencesView(session: session).id(session.project?.directory)
        case .shots: ShotsWorkspaceView(session: session)
        case .training, .adapter: trainingScreen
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
