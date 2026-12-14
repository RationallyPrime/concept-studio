import SwiftUI

extension GPUJourneyView {
    // MARK: Cloud GPU

    var pods: some View {
        VStack(alignment: .leading, spacing: StudioStyle.contentSpacing) {
            StudioSection(
                title: "Choose a cloud GPU",
                subtitle: workspace.computerSubtitle
            ) {
                Form {
                    Picker("Use this GPU for", selection: $workspace.rentsCaptionServer) {
                        Text("Captioning").tag(true)
                        Text("Training").tag(false)
                    }
                    .disabled(workspace.hasRunningPod || workspace.isBusy)
                    if workspace.rentsCaptionServer {
                        TextField("Caption model", text: $workspace.captionModel)
                        TextField("Minimum model memory (GB)", value: $workspace.captionMemoryGB, format: .number)
                            .help(
                                "32 GB was measured for CapQwen3.6 and Qwen3-VL-8B. "
                                    + "Set the requirement for a custom model here."
                            )
                    } else {
                        trainerPicker
                        Text("Shared with Training; changing the model here updates your training plan too.")
                            .font(.callout).foregroundStyle(StudioStyle.supportingText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Picker("Number of GPUs", selection: $workspace.gpuCount) {
                        ForEach([1, 2, 4], id: \.self) { Text("\($0)").tag($0) }
                    }
                    .disabled(workspace.hasRunningPod || workspace.isBusy)
                    .onChange(of: workspace.gpuCount) { _, _ in Task { await workspace.refreshOffers() } }
                    Text(
                        workspace.gpuCount == 1
                            ? "Captioning and training share this GPU, one after the other."
                            : "One GPU captions while the others train."
                    )
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
                }.formStyle(.columns)
                if !workspace.hasProvider, !workspace.demoMode {
                    RunPodAccountPrompt()
                }
                gatedTrainingNotice
                if workspace.gatedModelWithoutHubToken != nil
                    || session.huggingFace.status.needsSignIn
                    || session.huggingFace.errorMessage != nil {
                    HuggingFaceAccountView(session: session)
                }
                CloudGPUList(workspace: workspace)
                Button("Refresh prices and availability") { Task { await workspace.refreshOffers() } }
                    .disabled(workspace.isBusy)
                StudioTermsHelp(terms: [
                    .cloudGPU, .secureVsCommunityCloud, .trainer, .vram, .gatedModel, .capQwen, .vllm,
                ])
            }
            Divider()
            StudioSection(
                title: "Training storage",
                subtitle: "Your training files (the base model, your images and the trained result) live on "
                    + "RunPod while you train. Keep them on the cloud GPU's own disk, or on saved storage you can "
                    + "reuse with any cloud GPU in the same data centre. RunPod bills storage directly to your "
                    + "RunPod account, including while the cloud GPU is stopped."
            ) {
                StudioTermsHelp(terms: [.podDisk, .networkStorage, .secureVsCommunityCloud])
                Form {
                    Picker("Storage", selection: Binding(
                        get: { workspace.selectedVolume },
                        set: { workspace.chooseStorage($0) }
                    )) {
                        Text("The cloud GPU's own disk · 300 GB").tag("")
                        ForEach(workspace.volumes) { volume in
                            Text("\(volume.name) · \(volume.size) GB · \(volume.dataCenter)").tag(volume.id)
                        }
                    }
                    .disabled(workspace.hasRunningPod)
                    .onChange(of: workspace.selectedVolume) { _, _ in workspace.selectAvailableOffer() }
                }.formStyle(.columns)
                if workspace.selectedVolume.isEmpty, !workspace.hasRunningPod {
                    Text(
                        "The disk comes with the cloud GPU. Stopping the cloud GPU keeps your files; removing it "
                            + "deletes them. When training finishes, the trained model is published to your Hugging Face "
                            + "account if you chose a destination there and a Secure Cloud GPU, or saved to your Mac."
                    )
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
                    .fixedSize(horizontal: false, vertical: true)
                }
                if let volume = workspace.volumes.first(where: { $0.id == workspace.selectedVolume }) {
                    Text("Only cloud GPUs in \(volume.dataCenter), where this storage lives, can use it.")
                        .font(.callout).foregroundStyle(StudioStyle.supportingText)
                }
                if workspace.volumes.isEmpty, !workspace.demoMode,
                   let url = URL(string: "https://console.runpod.io/storage") {
                    Link("Create saved storage in RunPod", destination: url).foregroundStyle(StudioStyle.accent)
                }
                if workspace.hasRunningPod {
                    if let storage = workspace.storage {
                        if storage.workspaceScoped == true {
                            LabeledContent("Workspace used", value: bytes(storage.usedBytes))
                        } else {
                            Text("This pod image reports shared-host usage. Update its image to see workspace usage.")
                                .font(.callout).foregroundStyle(StudioStyle.supportingText)
                        }
                        if storage.workspaceScoped == true, storage.totalBytes > 0 {
                            LabeledContent("Workspace free", value: bytes(storage.freeBytes))
                            LabeledContent("Workspace total", value: bytes(storage.totalBytes))
                        }
                        LabeledContent("Dataset copies", value: bytes(storage.datasetsBytes))
                        LabeledContent("Eligible dataset cleanup", value: bytes(storage.reclaimableDatasetBytes))
                    }
                    HStack {
                        Button("Refresh storage usage") { Task { await workspace.refreshStorage() } }
                        Button("Clean completed dataset copies") { Task { await workspace.cleanupDatasets() } }
                            .disabled(workspace.serviceUnavailableReason("cleanup-datasets") != nil)
                    }.disabled(workspace.isBusy || workspace.isStopping)
                    if let reason = workspace.serviceUnavailableReason("cleanup-datasets") {
                        Text(reason).font(.callout).foregroundStyle(StudioStyle.supportingText)
                    }
                    Text(
                        "Cleanup keeps active inputs and the last three resumable datasets. "
                            + "Checkpoints, models, generated results and unknown or failed runs stay on storage."
                    )
                    .font(.caption).foregroundStyle(StudioStyle.supportingText)
                }
            }
            Divider()
            spending.id("spending")
            if !workspace.keptPods.isEmpty {
                Divider()
                keptComputers
            }
        }
    }

    @ViewBuilder private var gatedTrainingNotice: some View {
        if !workspace.rentsCaptionServer, !workspace.demoMode, let gated = workspace.exactModelRow, gated.source.gated {
            VStack(alignment: .leading, spacing: 6) {
                if workspace.gatedModelWithoutHubToken != nil {
                    Text(
                        "\(gated.displayName) (\(gated.modelRef)) is a gated model. To train it, sign in with "
                            + "Hugging Face below and accept its licence on the model’s Hugging Face page with the same "
                            + "account. Models that are not gated train without a Hugging Face account."
                    )
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
                    .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(
                        "\(gated.displayName) (\(gated.modelRef)) is a gated model. Before renting a cloud GPU, "
                            + "make sure your connected Hugging Face account has accepted its licence on the model page, "
                            + "or choose an ungated model."
                    )
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
                    .fixedSize(horizontal: false, vertical: true)
                }
                if let url = gated.huggingFaceURL {
                    Link("Open \(gated.displayName) on Hugging Face", destination: url)
                        .foregroundStyle(StudioStyle.accent)
                }
            }
        }
    }

    private var keptComputers: some View {
        StudioSection(
            title: "Stopped, kept",
            subtitle: "Your cached models and files stay here while you use another GPU."
        ) {
            ForEach(workspace.keptPods, id: \.pod.id) { kept in
                VStack(alignment: .leading, spacing: 6) {
                    Text(kept.pod.name ?? kept.pod.id).font(.headline)
                    Text(workspace.keptContents(kept)).font(.callout)
                    Text(workspace.keptStorageCost(kept)).font(.callout).foregroundStyle(StudioStyle.supportingText)
                    HStack {
                        Button(
                            "Start · " + StudioMoney
                                .perHour(workspace.compute?.resumeRate(for: kept) ?? kept.hourlyRate)
                        ) {
                            if workspace.hasRunningPod {
                                keptToStart = kept.pod.id
                            } else { Task { await workspace.startKeptPod(id: kept.pod.id) } }
                        }
                        Button("Remove…", role: .destructive) {
                            diskToRemove = DiskRemoval(
                                id: kept.pod.id, kept: true,
                                outputs: workspace.undeliveredKeptPodOutputs(id: kept.pod.id),
                                sharedStorage: !kept.volumeID.isEmpty && !kept.volumeID.hasPrefix("pod:")
                            )
                        }
                    }.disabled(workspace.isBusy || workspace.isStopping)
                }.padding(.vertical, 8)
            }
        }
    }

    private func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    private var spending: some View {
        StudioSection(
            title: "Control your spending",
            subtitle: "RunPod bills you directly. ConceptStudio is not part of RunPod; "
                + "sign-up links in the app use a referral link."
        ) {
            Form {
                if workspace.quotedHourlyRate > 0 || workspace.hasRunningPod {
                    let rate = workspace.hasRunningPod
                        ? workspace.pod?.cost ?? workspace.quotedHourlyRate
                        : workspace.quotedHourlyRate
                    LabeledContent("Price") {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(StudioMoney.perHour(rate))
                                .font(.headline).monospacedDigit()
                            if let estimate = estimatedRunCost(hourlyRate: rate) {
                                Text(estimate.summary)
                                    .font(.callout).monospacedDigit()
                                    .foregroundStyle(StudioStyle.supportingText)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                if workspace.hasRunningPod {
                    LabeledContent("Spending limit") {
                        Text(StudioMoney.format(workspace.activeBudget ?? workspace.budget)).monospacedDigit()
                    }
                    TextField("Raise the limit to (USD)", value: $newBudget, format: .number)
                } else {
                    TextField("Spending limit (USD)", value: $workspace.budget, format: .number)
                }
                Toggle("Keep this cloud GPU running while idle", isOn: $workspace.keepsRunningWhenIdle)
                    .help(
                        "ConceptStudio won't stop it for sitting idle, for example while you map or review. "
                            + "The spending limit still applies."
                    )
                TextField("Stop after idle minutes", value: Binding(
                    get: { workspace.idleMinutes },
                    set: { workspace.idleMinutes = GPUWorkspace.normalizedIdleMinutes($0) }
                ), format: .number.grouping(.never))
                    .disabled(workspace.keepsRunningWhenIdle)
            }.formStyle(.columns)
            if workspace.hasRunningPod, workspace.agentReadyAt == nil {
                Text(
                    "Starting your cloud GPU. Idle timing begins when it is ready; "
                        + "the spending limit still applies."
                )
                .font(.callout).foregroundStyle(StudioStyle.supportingText)
                .fixedSize(horizontal: false, vertical: true)
            }
            if workspace.hasRunningPod, !workspace.demoMode {
                StudioNotice(
                    workspace.watchdogProtection.summary,
                    symbol: workspace.watchdogProtection.symbol
                )
            }
            if workspace.hasRunningPod {
                Button("Raise spending limit…") { raiseBudget() }
                    .disabled((newBudget ?? 0) <= (workspace.activeBudget ?? workspace.budget))
                    .help("The limit can only go up while the cloud GPU runs. You confirm the new amount first.")
            } else if workspace.quotedHourlyRate <= 0 {
                Text("Choose an available cloud GPU to see its price.")
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
            }
            if !workspace.hasRunningPod, !workspace.rentsCaptionServer { prerequisitesNotice(beforeBilling: true) }
            if let pod = workspace.pod {
                if let explanation = workspace.offlineSpendExplanation {
                    Text(explanation).font(.callout).foregroundStyle(StudioStyle.supportingText)
                    if !workspace.hasRunningPod { additionalAllowanceControls(podID: pod.id) }
                }
                if !workspace.hasRunningPod {
                    Button(
                        "Start this stopped cloud GPU · "
                            + StudioMoney
                            .perHour(
                                workspace.saved
                                    .map { workspace.compute?.resumeRate(for: $0) ?? $0.hourlyRate } ?? 0
                            )
                    ) {
                        Task { await workspace.startStoppedComputer() }
                    }.disabled(workspace.isBusy)
                    Text(workspace.outputCustodyExplanation)
                        .font(.callout).foregroundStyle(StudioStyle.supportingText)
                }
                if workspace.saved?.adoptedOutputsUnsettled == true { recoveredOutputControls(podID: pod.id) }
                if workspace.hasUndeliveredPodOutputs, !workspace.hasRunningPod {
                    Text(
                        "Unsaved outputs keep this cloud GPU from being removed. "
                            + workspace.stoppedPodDiskCostExplanation
                    )
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
                    let shared = !workspace.currentVolumeID.hasPrefix("pod:")
                    Button(
                        shared ? "Remove without collecting these outputs…" : "Remove anyway and delete these outputs…",
                        role: .destructive
                    ) {
                        diskToRemove = DiskRemoval(
                            id: pod.id, kept: false, outputs: workspace.undeliveredPodOutputs, sharedStorage: shared
                        )
                    }
                    .disabled(workspace.isBusy)
                    .help(
                        shared ? "Removing the cloud GPU ends collection of these outputs through Compute."
                            : "Deletes the cloud GPU's disk with the outputs that were never published or saved."
                    )
                } else {
                    Button(
                        "Remove cloud GPU…",
                        role: .destructive
                    ) { diskToRemove = DiskRemoval(id: pod.id, kept: false, outputs: []) }
                        .disabled(workspace.hasUndeliveredPodOutputs)
                        .help("Publish or save outputs from the cloud GPU's disk before removing it.")
                }
            }
        }
    }

    struct DiskRemoval {
        let id: String
        let kept: Bool
        let outputs: [String]
        /// The outputs sit on a network volume that outlives the pod; only Compute's collection path ends.
        var sharedStorage = false

        var title: String {
            outputs.isEmpty ? "Remove this cloud GPU and its disk?" : "Remove this cloud GPU and its unsaved outputs?"
        }

        var message: String {
            let disk = "Removing \(id) deletes its disk, including model caches and datasets. Separate storage remains."
            guard !outputs.isEmpty else { return disk }
            let listed = outputs.joined(separator: ", ")
            return disk + (sharedStorage
                ? " You will lose access through Compute to " + listed + "."
                : " This permanently deletes " + listed + ".")
        }
    }

    func removeConfirmedDisk(_ disk: DiskRemoval) async {
        let current = disk.kept ? workspace.undeliveredKeptPodOutputs(id: disk.id) : workspace.undeliveredPodOutputs
        guard Set(current).isSubset(of: Set(disk.outputs)) else {
            workspace.message = "The disk now holds other unsaved outputs. Review them before removing it."
            return
        }
        if disk.kept {
            await workspace.removeKeptPod(id: disk.id, discardingUndeliveredOutputs: !disk.outputs.isEmpty)
        } else if workspace.pod?.id == disk.id {
            await workspace.terminate(discardingUndeliveredOutputs: !disk.outputs.isEmpty)
        }
    }

    private func additionalAllowanceControls(podID: String) -> some View {
        HStack {
            TextField("Additional GPU allowance (USD)", value: $additionalAllowance, format: .number)
            Button("Authorize and start…") {
                if let amount = additionalAllowance, amount.isFinite, amount > 0 {
                    restartToConfirm = (podID, amount)
                }
            }.disabled(workspace.isBusy || !(additionalAllowance.map { $0.isFinite && $0 > 0 } ?? false))
        }
        .confirmationDialog("Authorize additional GPU spend?", isPresented: Binding(
            get: { restartToConfirm != nil }, set: { if !$0 { restartToConfirm = nil } }
        ), presenting: restartToConfirm) { restart in
            Button("Authorize \(StudioMoney.format(restart.amount)) and start") {
                Task { await workspace.startStoppedComputer(additionalAllowance: restart.amount, forPodID: restart.id) }
            }
        } message: { restart in
            Text(
                "The cloud GPU \(restart.id) can spend another \(StudioMoney.format(restart.amount)) "
                    + "above the upper estimate from its previous rental time. " + ComputePresentation.spendingNotice
            )
        }
    }

    private func recoveredOutputControls(podID: String) -> some View {
        Button("I have saved the recovered outputs…") { recoveredPodToAcknowledge = podID }
            .confirmationDialog("Have you saved the outputs from this recovered cloud GPU?", isPresented: Binding(
                get: { recoveredPodToAcknowledge != nil }, set: { if !$0 { recoveredPodToAcknowledge = nil } }
            ), presenting: recoveredPodToAcknowledge) { id in
                Button("I verified my copy") { workspace.acknowledgeAdoptedOutputs(forPodID: id) }
            } message: { id in
                Text(
                    "Confirm only after checking your copy of the recovered files from \(id). "
                        + "ConceptStudio will still protect any training or generated outputs it tracks individually."
                )
            }
    }

    var podsActionBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            Text(ComputePresentation.spendingNotice)
                .font(.callout).foregroundStyle(StudioStyle.supportingText)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Button(
                    workspace.quotedHourlyRate > 0
                        ? "Rent cloud GPU · \(StudioMoney.perHour(workspace.quotedHourlyRate))"
                        : "Choose a cloud GPU first"
                ) {
                    Task { await workspace.rent() }
                }
                .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                .disabled(workspace.isBusy || workspace.hasRunningPod || workspace.quotedHourlyRate <= 0)
                .help("Renting starts GPU billing, so it has no keyboard shortcut.")
                if workspace.hasRunningPod {
                    Text("A cloud GPU is already running.")
                        .font(.callout).foregroundStyle(StudioStyle.supportingText)
                } else if let estimate = estimatedRunCost(hourlyRate: workspace.quotedHourlyRate) {
                    Text(estimate.summary)
                        .font(.callout).monospacedDigit()
                        .foregroundStyle(StudioStyle.supportingText)
                        .lineLimit(2)
                } else if workspace.quotedHourlyRate <= 0 {
                    Text("Choose an available cloud GPU to see its price.")
                        .font(.callout).foregroundStyle(StudioStyle.supportingText)
                }
            }
        }
        .padding(.top, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .instantPrintGround()
    }

    private func estimatedRunCost(hourlyRate: Double) -> MeasuredRunCostEstimate? {
        let itemCount = workspace.datasetItemCount > 0 ? workspace.datasetItemCount : session.publishingImages.count
        return MeasuredRunCostEstimate.estimate(for: workspace, hourlyRate: hourlyRate, itemCount: itemCount)
    }

    private func raiseBudget() {
        let current = workspace.activeBudget ?? workspace.budget
        guard let target = newBudget, target > current else { return }
        Task {
            let rate = workspace.pod.map(\.cost).flatMap { $0 > 0 ? $0 : nil }
            guard await session.ask(.raiseBudget(from: current, to: target, hourlyRate: rate)) == .confirm
            else { return }
            if workspace.raiseBudget(to: target) { newBudget = nil }
        }
    }
}

struct MeasuredRunCostEstimate: Equatable {
    let lowUSD: Double
    let highUSD: Double

    private static let secondsPerStep: [String: (low: Double, high: Double)] = [
        "qwen-image-2.1/aitoolkit": (0.38, 0.62),
        "minimax-h3/aitoolkit": (0.40, 0.65),
        "ltx-2.3/ltx": (2.40, 3.80),
        "ltx-2.5/ltx": (2.80, 4.40),
    ]

    @MainActor
    static func estimate(for workspace: GPUWorkspace, hourlyRate: Double, itemCount: Int) -> Self? {
        guard !workspace.rentsCaptionServer,
              hourlyRate.isFinite, hourlyRate > 0,
              workspace.gpuCount <= 2,
              let row = workspace.exactModelRow,
              row.recipeStatus == .verified,
              let rate = secondsPerStep["\(row.id)/\(row.trainer)"] else { return nil }
        let steps = workspace.trainerSteps(items: itemCount)
        guard steps > 0 else { return nil }
        let low = max(0.01, (Double(steps) * rate.low / 3600) * hourlyRate)
        let high = max(low, (Double(steps) * rate.high / 3600) * hourlyRate)
        return Self(lowUSD: low, highUSD: high)
    }

    var summary: String {
        let lowText = StudioMoney.format(lowUSD)
        let highText = StudioMoney.format(highUSD)
        let range = lowText == highText ? "~\(highText)" : "\(lowText)–\(highText)"
        return "Estimated training compute \(range) · excludes setup, class-image generation and storage"
    }
}
