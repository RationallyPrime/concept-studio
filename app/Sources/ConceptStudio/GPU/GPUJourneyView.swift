import AppKit
import Charts
import SwiftUI

enum MonitorTab: String, CaseIterable, Identifiable {
    case progress = "Progress"
    case tensorBoard = "TensorBoard"
    case log = "Training log"
    case results = "Generated results"
    case runs = "Saved runs"

    var id: Self {
        self
    }
}

struct GPUJourneyView: View {
    let session: StudioSession
    @Bindable var workspace: GPUWorkspace
    let step: StudioStep
    /// The journey footer already shows spend and Stop everything; the Welcome sheet does not.
    var showsSpendControls = true
    var opensLimits = false
    @State var newBudget: Double?
    @State var keptToStart: String?
    @State var diskToRemove: DiskRemoval?
    @State var additionalAllowance: Double?
    @State var restartToConfirm: (id: String, amount: Double)?
    @State var recoveredPodToAcknowledge: String?

    init(session: StudioSession, step: StudioStep, showsSpendControls: Bool = true, opensLimits: Bool = false) {
        self.session = session
        workspace = session.gpu
        self.step = step
        self.opensLimits = opensLimits
        self.showsSpendControls = showsSpendControls
    }

    var datasetRepo: String {
        session.repoID
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            status
            if workspace.demoMode {
                StudioNotice(
                    "Demo cloud GPU and prices. No cloud GPU is rented and there are no charges.",
                    symbol: "leaf"
                )
            }
            if let trigger = workspace.lastWatchdogTrigger {
                StudioNotice(trigger.summary, symbol: "exclamationmark.triangle")
            }
            switch step {
            case .pods:
                ScrollViewReader { scroll in
                    ScrollView { pods.padding(.bottom, 12) }
                        .onAppear { if opensLimits { scroll.scrollTo("spending", anchor: .top) } }
                }
                .safeAreaInset(edge: .bottom, spacing: 0) { podsActionBar }
            case .training:
                ScrollView { training.padding(.bottom, 12) }
                    .safeAreaInset(edge: .bottom, spacing: 0) { trainingActionBar }
            case .monitor:
                monitor
            default:
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task { if workspace.hasProvider, workspace.offers.isEmpty { await workspace.refreshOffers() } }
        .confirmationDialog("Stop the running GPU and start this kept GPU?", isPresented: Binding(
            get: { keptToStart != nil }, set: { if !$0 { keptToStart = nil } }
        )) {
            Button("Switch cloud GPU") {
                if let id = keptToStart { Task { await workspace.startKeptPod(id: id) } }
            }
        } message: {
            Text("The running GPU will stop first. Its files and storage are kept. "
                + ComputePresentation.spendingNotice)
        }
        .confirmationDialog(
            diskToRemove?.title ?? "Remove cloud GPU?", isPresented: Binding(
                get: { diskToRemove != nil }, set: { if !$0 { diskToRemove = nil } }
            ), presenting: diskToRemove
        ) { disk in
            Button(disk.outputs.isEmpty ? "Remove and delete disk" : "Remove and delete outputs", role: .destructive) {
                Task { await removeConfirmedDisk(disk) }
            }
        } message: { disk in Text(disk.message) }
    }

    // MARK: Training

    private var training: some View {
        VStack(alignment: .leading, spacing: StudioStyle.contentSpacing) {
            StudioSection(title: "Your training plan", paper: true) {
                Text(session.trainingPlanExplanation)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(spacing: 0) {
                    receiptRow(
                        "Training model",
                        workspace.trainingModelOptions(advancedUser: session.advancedUser)
                            .first { $0.tag == workspace.baseModel }?.label ?? workspace.baseModel
                    )
                    receiptRow(
                        workspace.usesLocalDataset ? "Training inputs" : "Published dataset",
                        workspace.fittingDigest != nil ? "Paired photographs · Ref2VA"
                            : workspace.usesLocalDataset ? "Included media and saved captions in this project"
                            : trainingDatasetRepo.isEmpty
                            ? "Publish your training media first" : trainingDatasetRepo
                    )
                    receiptRow(
                        workspace.usesLocalDataset ? "Transfer" : "Published revision",
                        workspace.usesLocalDataset ? "Direct authenticated upload when training starts"
                            : trainingDatasetRevision ?? "Latest revision on first download"
                    )
                    receiptRow(workspace.trainingLengthLabel, "\(workspace.steps)")
                    if workspace.isH3Training, workspace.trainingDatasetContainsVideo {
                        receiptRow("Train audio", workspace.trainAudio ? "On" : "Off")
                    }
                    receiptRow("Spending limit", StudioMoney.format(workspace.activeBudget ?? workspace.budget))
                }
                Text(workspace.fittingDigest != nil
                    ? "Training uploads the person, outfit, separate result and caption shown below."
                    : workspace.usesLocalDataset
                    ? "Training uploads the included media, selected segments and saved captions "
                    + "directly from this project."
                    : "Training downloads this published dataset. Publish again after changing included media, crops, "
                    + "segments or captions on this Mac.")
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
                Button("Refresh the plan") { Task { await workspace.refresh() } }
            }
            Divider()
            StudioSection(
                title: "What to train",
                subtitle: "Some models require you to accept their license in your Hugging Face account first."
            ) {
                Form {
                    trainerPicker
                    if session.advancedUser {
                        TextField("Starting model", text: $workspace.baseModel)
                            .help("Base diffusion model to train. Choose a compatible model for these images or clips.")
                            .disabled(workspace.isBusy || workspace.isTraining)
                    }
                    trainingDestinationFields
                }.formStyle(.columns)
                Text("This project's own destination. With Hugging Face connected and a Secure Cloud "
                    + "GPU, the trained model is published to this repository when training finishes. Without a "
                    + "connection, or on a Community Cloud GPU, it is saved in this project's results folder "
                    + "on your Mac.")
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
                    .fixedSize(horizontal: false, vertical: true)
                if !workspace.demoMode, let gated = workspace.exactModelRow, gated.source.gated,
                   !gated.license.showNotice {
                    Text("\(gated.displayName) (\(gated.modelRef)) is a gated model. Accept its licence on "
                        + "Hugging Face with the same account before renting a GPU.")
                        .font(.callout).foregroundStyle(StudioStyle.supportingText)
                        .fixedSize(horizontal: false, vertical: true)
                    if let url = gated.huggingFaceURL {
                        Link("Open \(gated.displayName) on Hugging Face", destination: url)
                            .foregroundStyle(StudioStyle.accent)
                    }
                }
                HuggingFaceAccountView(session: session)
                StudioTermsHelp(terms: [.baseModel, .trainer, .gatedModel, .secureVsCommunityCloud, .safetensors])
            }
            .task(id: session.project?.directory) { await session.fillDefaultTrainingOutput() }
            Divider()
            if !workspace.demoMode, session.project != nil, workspace.isH3Training || workspace.fittingDigest != nil {
                FittingTrainingView(session: session, workspace: workspace)
            }
            if workspace.fittingDigest == nil {
                TrainingInitializationView(workspace: workspace)
                Divider()
                TrainingAidsView(session: session, workspace: workspace)
                ReportPlanView(workspace: workspace)
            }
            Divider()
            StudioSection(title: "Run settings", subtitle: workspace.trainingLengthSubtitle) {
                if workspace.isH3Training, workspace.trainingDatasetContainsVideo {
                    H3AudioControls(workspace: workspace)
                }
                Form {
                    TextField(workspace.trainingLengthLabel, value: $workspace.steps, format: .number.grouping(.never))
                        .help(workspace.trainingLengthHelp)
                        .disabled(workspace.isBusy || workspace.isTraining)
                }.formStyle(.columns)
                SampleSwitch(workspace: workspace)
                TrainingBudgetView(session: session, workspace: workspace)
                prerequisitesNotice(beforeBilling: false)
                if !session.advancedUser {
                    let overrides = workspace.advancedTrainingOverrides + workspace.advancedInputOverrides(
                        expectedTriggers: (session.project?.job.concepts ?? []).map(\.trigger).joined(separator: ","),
                        expectedProfile: session.project?.job.profile ?? workspace.effectiveModelRow.captions
                            .imageProfile
                    )
                    if !overrides.isEmpty {
                        StudioNotice("Advanced settings still in force: " + overrides.joined(separator: "; ")
                            + ". Turn on Advanced user to edit them.")
                    }
                }
                if session.advancedUser {
                    DisclosureGroup("Advanced training controls") {
                        AdvancedTrainingControls(workspace: workspace).padding(.top, 12)
                            .disabled(workspace.isBusy || workspace.isTraining)
                    }
                }
                if workspace.hasRunningPod, let reason = workspace.trainingUnavailableReason {
                    StudioNotice(reason)
                }
                StudioTermsHelp(
                    terms: workspace.isH3Training && workspace.trainingDatasetContainsVideo
                        ? [.trainAudio, .trainingSteps, .budget]
                        : [.trainingSteps, .budget]
                )
            }
            if !workspace.repeatSourceRunID.isEmpty {
                StudioNotice(repeatNotice)
                Button("Use this project's current dataset instead") {
                    session.useCurrentTrainingDataset()
                }
            }
            Divider()
            RunHistoryView(session: session, workspace: workspace)
        }
    }

    private var trainingActionBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            HStack(spacing: 12) {
                Button(
                    workspace.needsTrainingImageSwap ? "Queue training" : "Start training",
                    systemImage: "play.fill"
                ) {
                    Task {
                        await session.fillDefaultTrainingOutput()
                        // Class images are captioned with the project's captioner, whose ChatGPT model list is
                        // otherwise only loaded on the Captioning screen.
                        if workspace.usesRegularization { await session.prepareChatGPTModels() }
                        await workspace.train(
                            datasetRepo: datasetRepo, output: session.trainingOutput,
                            captureLocal: session.captureTrainingInputs,
                            regularizationCaptioning: session.regularizationCaptioning
                        )
                    }
                }
                .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                .keyboardShortcut(.return, modifiers: .command)
                .help("Start training (⌘↩)")
                .disabled(workspace.isBusy || workspace.isTraining || !workspace
                    .hasRunningPod && !workspace.needsTrainingImageSwap || session.busy || session
                    .editing || (workspace.trainingUnavailableReason != nil && !workspace.needsTrainingImageSwap)
                    || workspace.fittingTrainingIssue != nil
                    || (!workspace.usesLocalDataset && trainingDatasetRepo.isEmpty))
                if workspace.needsTrainingImageSwap {
                    Text("Compute will show the price to switch from the H3 render pod.")
                        .font(.callout).foregroundStyle(StudioStyle.supportingText)
                } else if !workspace.hasRunningPod {
                    Text("Rent a cloud GPU first.")
                        .font(.callout).foregroundStyle(StudioStyle.supportingText)
                } else if let reason = workspace.trainingUnavailableReason {
                    Text(reason)
                        .font(.callout).foregroundStyle(StudioStyle.supportingText)
                        .lineLimit(2)
                }
            }
        }
        .padding(.top, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .instantPrintGround()
    }

    // MARK: Monitor

    private var monitor: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                ViewThatFits(in: .horizontal) {
                    monitorPicker.pickerStyle(.segmented).labelsHidden().fixedSize()
                    monitorPicker.pickerStyle(.menu).frame(maxWidth: 240)
                }
                Spacer(minLength: 0)
                Button("Refresh progress", systemImage: "arrow.clockwise") { Task { await workspace.refresh() } }
                    .disabled(workspace.isBusy || workspace.isStopping)
                    .keyboardShortcut("r", modifiers: .command)
            }
            switch session.monitorTab {
            case .progress: ScrollView { progress.padding(.bottom, 12) }
            case .tensorBoard: tensorBoard.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            case .log: log
            case .results: ScrollView { GenerationView(workspace: workspace).padding(.bottom, 12) }
            case .runs: ScrollView { RunHistoryView(session: session, workspace: workspace).padding(.bottom, 12) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if workspace.monitoredResultState == .pending {
                monitorPendingActionBar
            }
        }
    }

    private var monitorPendingActionBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            HStack(spacing: 12) {
                Button("Retrieve now", systemImage: "arrow.down.circle") {
                    Task { await workspace.collectMonitoredRun() }
                }
                .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                .keyboardShortcut(.return, modifiers: .command)
                .help("Retrieve the trained model (⌘↩)")
                .disabled(workspace.isBusy)
                if workspace.isBusy { ProgressView().controlSize(.small) }
                Text("The trained model is still on the cloud GPU's storage.")
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
                    .lineLimit(2)
            }
        }
        .padding(.top, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .instantPrintGround()
    }

    private var monitorPicker: some View {
        Picker("Monitor", selection: Bindable(session).monitorTab) {
            ForEach(MonitorTab.allCases) { Text($0.rawValue).tag($0) }
        }
    }

    @ViewBuilder private var tensorBoard: some View {
        if workspace.demoMode {
            ContentUnavailableView(
                "TensorBoard connects to a real training run",
                systemImage: "chart.xyaxis.line",
                description: Text("The offline demo uses the Progress tab. No training server is contacted.")
            )
        } else if !workspace.runID.isEmpty, !workspace.monitoringCurrentRun {
            ContentUnavailableView(
                "TensorBoard is on the active run",
                systemImage: "chart.xyaxis.line",
                description: Text("Use Progress for the selected run’s saved measurements.")
            )
        } else if workspace.podImageRefused {
            ContentUnavailableView(
                "TensorBoard unavailable", systemImage: "chart.xyaxis.line",
                description: Text(GPUWorkspace.refusedPodImageMessage)
            )
        } else if !workspace.hasRunningPod || workspace.tensorBoardURL == nil {
            ContentUnavailableView(
                "No running cloud GPU",
                systemImage: "server.rack",
                description: Text("Rent a cloud GPU and start training to view its detailed TensorBoard charts.")
            )
        } else if let reason = workspace.serviceUnavailableReason("tensorboard") {
            ContentUnavailableView("TensorBoard", systemImage: "chart.xyaxis.line", description: Text(reason))
        } else if let url = workspace.tensorBoardURL {
            TensorBoardView(
                url: url, token: workspace.agentToken,
                transport: workspace.serviceTransport(NoRedirectHTTPTransport(timeout: 30))
            )
        }
    }

    private var logText: String {
        if !workspace.monitoringCurrentRun {
            if workspace.monitoredRun == nil { return "There is no training log for this adapter yet." }
            return "The live log belongs to the active run. Inspect this run’s saved files for its logs."
        }
        return workspace.logs.isEmpty ? "Training logs will appear here as the run progresses." : workspace.logs
    }

    private var log: some View {
        ScrollView {
            Text(logText)
                .font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding(12)
        }
        .defaultScrollAnchor(.top, for: .alignment)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(InstantPrint.paper, in: RoundedRectangle(cornerRadius: 6))
        .environment(\.colorScheme, .light)
        .accessibilityLabel("Training log")
    }
}

extension GPUJourneyView {
    private var progress: some View {
        VStack(alignment: .leading, spacing: StudioStyle.contentSpacing) {
            StudioSection(title: "Learning curve") {
                if !workspace.monitoringCurrentRun, let run = workspace.monitoredRun {
                    Text("Selected saved run · " + run.startedAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.callout).foregroundStyle(StudioStyle.supportingText)
                }
                if workspace.curveDisplay != .available {
                    ContentUnavailableView(
                        workspace.curveDisplay.title,
                        systemImage: "chart.xyaxis.line",
                        description: Text(workspace.curveDisplay.explanation)
                    )
                    if workspace.curveDisplay == .noRun {
                        Button("Go to Training") { session.step = .training }
                    } else if workspace.curveDisplay == .waiting {
                        if let drawing = workspace.regularizationProgress {
                            ProgressView(value: Double(drawing.ready), total: Double(drawing.planned)) {
                                Text(drawing.text)
                            }.controlSize(.small)
                        } else {
                            ProgressView("Waiting for a training measurement").controlSize(.small)
                        }
                    }
                } else {
                    Chart(workspace.monitoredPoints) { point in
                        LineMark(x: .value("Training step", point.step), y: .value("Training loss", point.loss))
                            .foregroundStyle(StudioStyle.accent)
                    }
                    .chartXAxisLabel("Training step").chartYAxisLabel("Loss")
                    .frame(minHeight: 200, idealHeight: 260)
                    Text(workspace.curveDisplay.explanation)
                        .font(.callout).foregroundStyle(StudioStyle.supportingText)
                }
            }
            Divider()
            SampleGridView(workspace: workspace) { try session.endpoint() }
            Divider()
            TrainingResultSection(
                state: workspace.monitoredResultState, busy: workspace.isBusy,
                localFolder: workspace.monitoredResult?.localFolder, showsRetrieveButton: false
            ) {
                Task { await workspace.collectMonitoredRun() }
            }
        }
    }
}

struct TrainingResultSection: View {
    let state: TrainingResult.State?
    let busy: Bool
    var localFolder: String?
    var showsRetrieveButton = true
    let retrieve: () -> Void

    var body: some View {
        StudioSection(title: "Your trained model") {
            switch state {
            case nil, .training?:
                Text("When training finishes, the model is uploaded to your Hugging Face repository, or saved in "
                    + "this project's results folder if Hugging Face is not connected.")
                    .foregroundStyle(StudioStyle.supportingText).fixedSize(horizontal: false, vertical: true)
            case .pending?:
                if let localFolder {
                    savedCopy(in: localFolder)
                    StudioNotice("Hugging Face publication is pending.", symbol: "arrow.up.circle")
                } else {
                    StudioNotice(
                        "The trained model is still only on the cloud GPU's storage. Retrieve it before you "
                            + "stop the cloud GPU.",
                        symbol: "exclamationmark.triangle"
                    )
                }
                if showsRetrieveButton {
                    HStack(spacing: 12) {
                        Button("Retrieve now", systemImage: "arrow.down.circle", action: retrieve)
                            .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                            .keyboardShortcut(.return, modifiers: .command)
                            .help("Retrieve the trained model (⌘↩)")
                            .disabled(busy)
                        if busy { ProgressView().controlSize(.small) }
                    }
                }
            case let .pushed(repo)?:
                Label("Published to \(repo)", systemImage: "checkmark.circle").font(.headline)
                if let url = URL(string: "https://huggingface.co/\(repo)") {
                    Link("Open on Hugging Face", destination: url).foregroundStyle(StudioStyle.accent)
                }
            case let .saved(folder)?:
                savedCopy(in: folder)
            case .failed?:
                Label(
                    "The run ended without a trained model. Read the training log for the cause.",
                    systemImage: "exclamationmark.triangle"
                )
            }
            StudioTermsHelp(terms: [.loss, .tensorBoard, .checkpoint, .safetensors])
        }
    }

    @ViewBuilder private func savedCopy(in folder: String) -> some View {
        let url = URL(fileURLWithPath: folder, isDirectory: true)
        let folderName = FileManager.default.displayName(atPath: folder)
        let displayName = folderName.isEmpty ? url.lastPathComponent : folderName
        let parentName = url.deletingLastPathComponent().lastPathComponent
        Label("Saved to \(displayName)", systemImage: "checkmark.circle").font(.headline)
            .help(folder)
        Text(parentName.isEmpty
            ? "Saved on this Mac."
            : "Saved in \(parentName) on this Mac.")
            .font(.callout).foregroundStyle(StudioStyle.supportingText)
        Button("Reveal in Finder", systemImage: "folder") {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }
}

extension StudioSession {
    var demoComputeStep: StudioStep? {
        guard gpu.demoMode else { return nil }
        return gpu.runID.isEmpty ? .pods : .monitor
    }

    var hasStoppableCloudWork: Bool {
        gpu.hasRunningPod || gpu.isStopping || compute.hasRecoveryWork || compute.isStarting || cockpitPodRental?
            .mayBeBilling == true
    }

    var isStoppingCloudWork: Bool {
        gpu.isStopping || cockpitPodRental?.stopRequested == true
    }

    func requestStopEverything() {
        Task { [gpu] in
            guard gpu === self.gpu else { return }
            var discardingPendingResult = false
            if gpu.resultNeedsSaving {
                switch await ask(.stopWithPendingResult) {
                case .confirm:
                    await gpu.retrieveResult()
                    guard !gpu.resultNeedsSaving else { return }
                case .alternate: discardingPendingResult = true
                case .cancel: return
                }
            }
            guard gpu === self.gpu else { return }
            await stopEverything(discardingPendingResult: discardingPendingResult)
        }
    }

    func stopEverything(discardingPendingResult: Bool = false) async {
        // The shared queue and its project receipts remain real while the demo is open.
        if demoMode || gpu.demoMode {
            let demo = gpu
            guard demo.demoMode else { return }
            await leaveComputerRunning()
            await demo.stopEverything(discardingPendingResult: discardingPendingResult)
            if demo.pod?.status == "EXITED" { demo.message = "Demo GPU stopped. No charges." }
            return
        }
        guard !compute.stoppingAll else { return }
        compute.stoppingAll = true
        defer { compute.stoppingAll = false }
        for job in compute.jobs.records where job.state == .waiting {
            do { try compute.jobs.cancelWaiting(job.id) } catch { errorMessage = error.localizedDescription }
        }
        await compute.cancelAdmission()
        await compute.stopRecoveryPods()
        async let h3Failure = stopRetainedH3()
        await stopTrainingWork(discardingPendingResult: discardingPendingResult)
        if let failure = await h3Failure {
            errorMessage = [errorMessage, failure].compactMap(\.self).joined(separator: "\n\n")
        }
    }

    private func stopRetainedH3() async -> String? {
        guard let cockpitPodRental, cockpitPodRental.mayBeBilling else { return nil }
        if await cockpitPodRental.stop() { return nil }
        return cockpitPodRental.problem ?? "RunPod did not confirm that H3 Lab stopped."
    }
}

extension GPUJourneyView {
    private var status: some View {
        HStack(alignment: .center, spacing: 16) {
            statusChip("Cloud GPU", workspace.computerStatus)
            if step == .training || step == .monitor {
                statusChip("Training", workspace.trainingStatus)
            }
            Text(workspace.failure == workspace.message ? "" : workspace.message).font(.callout)
                .foregroundStyle(StudioStyle.supportingText)
                .lineLimit(2).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            Spacer(minLength: 0)
            if workspace.isBusy || workspace.isStopping { ProgressView().controlSize(.small) }
            if showsSpendControls, workspace.hasRunningPod {
                Text("GPU spend · \(workspace.estimatedSpendText)")
                    .font(.headline).monospacedDigit()
                Button(session.isStoppingCloudWork ? "Stopping…" : "Stop everything", systemImage: "stop.circle") {
                    session.requestStopEverything()
                }.disabled(session.isStoppingCloudWork)
            }
        }
    }

    private func statusChip(_ title: String, _ value: String) -> some View {
        HStack(spacing: 7) {
            Text(title).font(.system(size: 13.5, weight: .semibold))
            PrintStateChip(state: .other(value)).environment(\.colorScheme, .light)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title): \(value)")
    }
}
