import ConceptCore
import SwiftUI

struct StudioRootView: View {
    @Bindable var session: StudioSession
    @State private var showingDefinitions = false
    @State private var mediaViewer: MediaViewerSelection?

    var body: some View {
        Group {
            if session.project == nil {
                WelcomeView(session: session)
            } else {
                journey
            }
        }
        .environment(\.openMediaViewer, OpenMediaViewer { item, items in
            mediaViewer = MediaViewerSelection(item: item, items: items)
        })
        .overlay {
            if let presented = mediaViewer {
                MediaViewer(session: session, selection: Binding(
                    get: { mediaViewer ?? presented }, set: { mediaViewer = $0 }
                )) {
                    mediaViewer = nil
                }
            }
        }
        .onChange(of: session.project?.directory) { _, _ in
            mediaViewer = nil
        }
        .tint(StudioStyle.accent)
        .frame(minWidth: 980, minHeight: 680)
        .background(WindowCloseGuard(session: session))
        .modifier(StudioSessionHooks(session: session))
        .modifier(StudioFailureAlert(session: session))
        .modifier(StudioPromptPresenter(session: session))
    }

    private var journey: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                sidebar
                VStack(spacing: 0) {
                    titleStrip
                    Group {
                        if session.workspace != .training || session.step == .review {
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
        .ignoresSafeArea(.container, edges: .top)
        .onChange(of: session.step, initial: true) { _, step in
            if session.workspace == .training, let step, step.usesRentedComputer { session.prepareGPUStep() }
        }
        .onChange(of: session.workspace) { _, workspace in
            mediaViewer = nil
            showingDefinitions = false
            if workspace == .training, session.step?.usesRentedComputer == true { session.prepareGPUStep() }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("ConceptStudio").font(.system(size: 15.5, weight: .bold)).foregroundStyle(InstantPrint.frameText)
                .padding(.leading, 96).frame(height: 38)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle()).gesture(WindowDragGesture())
            Rectangle().fill(InstantPrint.frameRule).frame(height: 1).padding(.trailing, 1)
            VStack(alignment: .leading, spacing: 2) {
                sidebarHeading("Production", bottom: 3)
                workspaceButton("References", symbol: "square.stack", workspace: .references) {
                    session.workspace = .references
                }
                workspaceButton("Shots", symbol: "film", workspace: .shots) { session.showShots() }
                    .disabled(session.shots == nil)
                    .help("Open the Shots workspace (⌘0)")
                workspaceButton("Cockpit", symbol: "movieclapper", workspace: .cockpit) {
                    if session.cockpit == nil, let project = session.project {
                        session.cockpit = H3CockpitRun(
                            project: project.directory,
                            preferences: session.preferences,
                            demo: session.demoMode
                        )
                    }
                    session.workspace = .cockpit
                }
            }
            .padding(.vertical, 8)
            Rectangle().fill(InstantPrint.frameRule).frame(height: 1).padding(.trailing, 1)
            // A short window tightens the spacing before any step has to scroll out of sight.
            ViewThatFits(in: .vertical) {
                stepList(compact: false)
                stepList(compact: true)
                ScrollView { stepList(compact: true) }.scrollIndicators(.never)
            }
            .frame(maxHeight: .infinity, alignment: .top)
            Rectangle().fill(InstantPrint.frameRule).frame(height: 1).padding(.trailing, 1)
            VStack(alignment: .leading, spacing: 2) {
                SettingsLink { sidebarAction("Settings", symbol: "gearshape") }
                    .buttonStyle(.plain)
                    .help("Accounts and settings (⌘,)")
                Button { session.requestClose() } label: {
                    sidebarAction(
                        session.demoMode ? "Leave the demo" : "Close project",
                        symbol: "rectangle.portrait.and.arrow.right"
                    )
                }
                .buttonStyle(.plain)
                .help(session.demoMode ? "Return to the Welcome screen (⇧⌘W)" : "Close this project (⇧⌘W)")
            }
            .padding(.vertical, 10)
        }
        .frame(width: 220)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(InstantPrint.frame)
    }

    private func workspaceButton(
        _ title: String, symbol: String, workspace: StudioWorkspace, action: @escaping () -> Void
    ) -> some View {
        let selected = session.workspace == workspace
        return Button(action: action) {
            sidebarAction(title, symbol: symbol, selected: selected)
                .background(selected ? InstantPrint.selectedStep : Color.clear)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func sidebarAction(_ title: String, symbol: String, selected: Bool = false) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol).font(.system(size: 16, weight: .light)).frame(width: 26)
            Text(title).font(.system(size: 14))
        }
        .foregroundStyle(selected ? Color.white : InstantPrint.frameItem)
        .padding(.leading, 24)
        .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func stepList(compact: Bool) -> some View {
        let hasConcepts = session.project?.job.concepts.isEmpty != true
        return VStack(alignment: .leading, spacing: 0) {
            stepGroup(
                "Prepare training data",
                session.journeySteps.filter { $0.rawValue < 3 },
                top: compact ? 10 : 22,
                compact: compact
            )
            if hasConcepts {
                stepGroup(
                    "Write captions",
                    Array(StudioStep.allCases.dropFirst(3).prefix(3)),
                    top: compact ? 12 : 36,
                    compact: compact
                )
            }
            stepGroup(
                "Train your model",
                hasConcepts ? [.pods, .training, .monitor] : [.pods],
                top: compact ? 12 : 36,
                compact: compact
            )
        }
        .padding(.bottom, compact ? 4 : 16)
    }

    private func stepGroup(_ title: String, _ steps: [StudioStep], top: CGFloat, compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: compact ? 1 : 2) {
            sidebarHeading(title, bottom: compact ? 3 : 10)
            ForEach(steps) { step in stepRow(step, height: compact ? 33 : 44) }
        }
        .padding(.top, top)
    }

    private func sidebarHeading(_ title: String, bottom: CGFloat) -> some View {
        Text(title).font(.system(size: 14.5, weight: .semibold)).foregroundStyle(InstantPrint.frameMuted)
            .padding(.leading, 23).padding(.bottom, bottom)
            .accessibilityAddTraits(.isHeader)
    }

    private func stepRow(_ step: StudioStep, height: CGFloat) -> some View {
        let selected = session.workspace == .training && (session.step ?? .images) == step
        return Button { session.showTraining(step) } label: {
            HStack(spacing: 14) {
                Image(systemName: step.symbol).font(.system(size: 18, weight: .light)).frame(width: 26)
                Text(step.title).font(.system(size: 15))
            }
            .foregroundStyle(selected ? Color.white : InstantPrint.frameItem)
            .padding(.leading, 14)
            .frame(width: 197, height: height, alignment: .leading)
            .background { if selected { RoundedRectangle(cornerRadius: 8).fill(InstantPrint.selectedStep) } }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.leading, 10)
        .overlay(alignment: .leading) {
            if selected { UnevenRoundedRectangle(bottomTrailingRadius: 3, topTrailingRadius: 3)
                .fill(InstantPrint.developer).frame(width: 8, height: height)
            }
        }
        .accessibilityLabel("\(step.title), step \(step.rawValue + 1) of \(StudioStep.allCases.count)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help("\(step.title) (⌘\(step.rawValue + 1))")
    }

    private var titleStrip: some View {
        let step = session.step ?? .images
        let title: String
        let explanation: String
        let definitionTerms: [StudioTerm]
        switch session.workspace {
        case .training:
            (title, explanation, definitionTerms) = (step.title, step.explanation, step.definitionTerms)
        case .cockpit:
            (title, explanation, definitionTerms) = ("Cockpit", "Render an H3 take on your ComfyUI pod.", [])
        case .references:
            (title, explanation, definitionTerms) = ("References", "Build and organize references for Shots.", [])
        case .shots:
            (title, explanation, definitionTerms) = (
                "Shots",
                "Plan the scene and frame its shot.",
                StudioContextHelp.shotsTerms
            )
        }
        return HStack(spacing: 10) {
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
        guard let project = session.project else { return nil }
        if session.workspace == .shots {
            let count = session.shots?.document.scenes.count ?? 0
            return count == 1 ? "1 scene" : "\(count) scenes"
        }
        guard session.workspace == .training else { return nil }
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
        if session.demoMode, let trigger = session.project?.job.concepts.first?.trigger { return "\(trigger) portrait" }
        return session.project?.directory.lastPathComponent ?? "Project"
    }

    private var footer: some View {
        HStack(spacing: 0) {
            Text(projectTitle).font(.system(size: 17, weight: .semibold)).foregroundStyle(InstantPrint.frameText)
                .lineLimit(1).help(session.project?.directory.path ?? "")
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
            Spacer(minLength: 16)
            if session.hasStoppableCloudWork {
                if session.gpu.hasRunningPod || session.gpu.isStopping {
                    Text("GPU spend · \(session.gpu.estimatedSpendText)")
                        .font(.system(size: 14, weight: .medium)).monospacedDigit()
                        .foregroundStyle(InstantPrint.frameItem)
                        .padding(.trailing, 14)
                }
                Button(session.isStoppingCloudWork ? "Stopping…" : "Stop everything") { session.requestStopEverything()
                }
                .buttonStyle(PrintButtonStyle(kind: .secondary)).frame(width: 150)
                .disabled(session.isStoppingCloudWork)
                .help("Cancel work and stop the cloud GPUs.")
                .padding(.trailing, 12)
            }
            if session.workspace == .training, session.step != .concepts, let following = session.nextStep {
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
        .frame(height: 72)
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
        case .references: ReferencesView(session: session).id(session.project?.directory)
        case .shots: ShotsWorkspaceView(session: session)
        case .training: trainingScreen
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
        case .pods, .training, .monitor:
            GPUJourneyView(session: session, step: session.step ?? .pods, showsSpendControls: false)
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
                session.gpu.projectFolder = destination.folder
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
