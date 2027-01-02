import Foundation

struct ComputeResumeApproval {
    let rate: Double
    let cap: Double
    let idle: Int
    let keepsRunning: Bool
    let account: String
}

struct ComputeSwap: Identifiable {
    let id = UUID()
    let message: String
    fileprivate let oldID: String
    fileprivate let account: String
    fileprivate let request: ComputeStart
}

private struct ComputeStart {
    let render: Bool
    let confirmSwapOnly: Bool
    let resumeID: String?
    let gpuLabel: String
    let rate: Double
    let cap: Double
    let idle: Int
    let keepsRunning: Bool
    let verify: @MainActor () async throws -> Void
    let start: @MainActor () async -> Void
}

/// The only admission point for a managed create or resume. The main-actor slot is taken
/// synchronously before the first provider read and held through durable receipt publication.
@MainActor @Observable
final class ComputeService {
    var gpu: GPUWorkspace
    var rental: CockpitPodRental
    let store: ComputeStore
    let jobs: ComputeJobList
    private(set) var swap: ComputeSwap?
    private(set) var isStarting = false
    var stoppingAll = false
    var buildingServerless = false {
        didSet { refreshAwake() }
    }

    var automaticCollections: [UUID: Int] = [:]
    @ObservationIgnored var lostRenderConnection: String?
    var leaveServerlessRendering = false

    @ObservationIgnored var jobsChanged: @MainActor () -> Void = {}
    @ObservationIgnored private var admission: Task<Void, Never>?
    @ObservationIgnored let awake = SleepAssertion.system()
    @ObservationIgnored var presentLicenceNotice: (@MainActor (ModelRow.License) async -> Bool)?
    @ObservationIgnored var confirmRefPackStop: (@MainActor (String) async -> Bool)?
    @ObservationIgnored var presentRefPackEndpointNotice: (@MainActor () async -> Bool)?
    var problem: String?
    private var resumeRates = [String: Double]()
    private var admittedAccount: String?

    func resumeRate(for record: SavedPod) -> Double {
        resumeRates[record.runpodKey + "/" + record.pod.id] ?? record.hourlyRate
    }

    var pendingTrainingName: String? {
        store.records.pending?.name
    }

    init(gpu: GPUWorkspace, rental: CockpitPodRental, store: ComputeStore) {
        self.gpu = gpu
        self.rental = rental
        self.store = store
        jobs = ComputeJobList(records: store.records.jobs) { records in try store.update { $0.jobs = records } }
        problem = store.failure
        attachTraining(gpu)
        attachRender(rental)
        jobs.changed = { [weak self] in
            self?.refreshAwake()
            self?.jobsChanged()
        }
        refreshAwake()
        jobs.permitsDispatch = { [weak self] id, endpoint in self?.canDispatch(to: id, external: endpoint) == true }
    }

    private func canDispatch(to id: String?, external: URL?) -> Bool {
        let serverless = external?.host == "api.runpod.ai"
        guard !stoppingAll, !hasRecoveryWork, !rental.stopRequested,
              store.records.recovery.isEmpty, store.records.awaitingStop == nil else { return false }
        if serverless { return id == nil }
        guard !isStarting, !gpu.isStopping else { return false }
        if external != nil { return id == nil }
        guard let id else { return false }
        let owner: String?
        let ready: Bool
        if gpu.pod?.id == id {
            owner = gpu.saved?.runpodKey
            ready = gpu.hasRunningPod && gpu.saved?.stopAwaitingReadback != true && owner == gpu.runpodKeyFingerprint
        } else {
            owner = rental.receipt?.account
            ready = rental.receipt?.id == id && rental.readyURL != nil && rental.receipt?.stopAwaitingReadback != true
        }
        guard let owner, !owner.isEmpty, ready else { return false }
        return owner == admittedAccount || owner == gpu.reconciledAccount
    }

    func attachTraining(_ workspace: GPUWorkspace) {
        gpu = workspace
        guard !workspace.demoMode else { return }
        workspace.compute = self
        workspace.computeJobs = jobs
    }

    var hasRecoveryWork: Bool {
        pendingTrainingName != nil || !gpu.strayPods.isEmpty || store.failure != nil
            || store.records.discovered.contains { $0.pod.isRunning }
    }

    func replaceRender(_ controller: CockpitPodRental) {
        if let receipt = controller.receipt { try? store.update { $0.render = receipt } }
        attachRender(controller)
    }

    func attachRender(_ controller: CockpitPodRental) {
        rental = controller
        controller.compute = self
        controller.restore(store.records.render)
    }

    func trainingStart(
        resumeID: String? = nil,
        allowance: Double? = nil,
        parked: Bool = false,
        confirmSwapOnly: Bool = false
    ) async {
        let workspace = gpu
        let record = parked ? gpu.keptPods.first { $0.pod.id == resumeID } : gpu.saved
        let rate = resumeID == nil ? gpu.quotedHourlyRate : record.map(resumeRate) ?? 0
        let selected = gpu.selectedGPU
        let count = gpu.gpuCount
        let volume = gpu.selectedVolume
        let template = try? gpu.podTemplateID
        let cap = allowance.map { (record?.accruedGPUCostUSD ?? 0) + $0 } ?? (parked ? record?.budget ?? 0 : gpu.budget)
        let idle = parked ? record?.idleMinutes ?? gpu.idleMinutes : gpu.idleMinutes
        let approval = ComputeResumeApproval(
            rate: rate,
            cap: cap,
            idle: idle,
            keepsRunning: parked ? record?.keepsRunningWhenIdle ?? false : gpu
                .keepsRunningWhenIdle,
            account: workspace.runpodKeyFingerprint
        )
        let request = ComputeStart(
            render: false,
            confirmSwapOnly: confirmSwapOnly,
            resumeID: resumeID,
            gpuLabel: resumeID.map { "disk " + $0 } ?? "\(count) × \(selected)",
            rate: rate,
            cap: cap,
            idle: idle, keepsRunning: approval.keepsRunning
        ) {
            guard let provider = workspace.provider else { throw StudioError.message("Add your RunPod key.") }
            if let resumeID, let record {
                guard record.temporaryStorage != true else { throw GPUWorkspace.nothingToRestart }
                let current = try await provider.status(id: resumeID)
                guard current.id == resumeID, current.status == "EXITED",
                      record.runpodKey.isEmpty || record.runpodKey == workspace.runpodKeyFingerprint,
                      let gpuID = current.gpu.id ?? record.pod.gpu.id,
                      let cloud = current.resolvedCloud ?? record.cloud else {
                    throw StudioError.message("RunPod could not verify the stopped disk and its GPU price.")
                }
                let offers = try await provider.offers(
                    count: current.gpu.count,
                    minCudaVersion: workspace.modelTable.minimumCUDA(record.trainer)
                )
                guard let offer = offers.first(where: { $0.gpuID == gpuID && $0.cloud == cloud }) else {
                    throw StudioError.message("RunPod has no current quote for this disk's GPU.")
                }
                let fresh = offer.price * Double(current.gpu.count)
                self.resumeRates[record.runpodKey + "/" + record.pod.id] = fresh
                guard fresh == rate else { throw Self.quoteChanged }
            } else {
                let offers = try await provider.offers(
                    count: count,
                    minCudaVersion: workspace.modelTable.minimumCUDA(workspace.trainer)
                )
                workspace.offers = offers
                guard workspace.selectedGPU == selected, workspace.gpuCount == count,
                      workspace.selectedVolume == volume,
                      workspace.quotedHourlyRate == rate, (try? workspace.podTemplateID) == template,
                      workspace.budget == cap, workspace.idleMinutes == idle,
                      workspace.keepsRunningWhenIdle == approval.keepsRunning else { throw Self.quoteChanged }
            }
        } start: {
            if let resumeID {
                if parked {
                    await workspace.resumeParkedPod(id: resumeID, approval: approval)
                } else { await workspace.resumeTrainingPod(
                    additionalAllowance: allowance,
                    forPodID: resumeID,
                    approval: approval
                ) }
            } else { await workspace.createTrainingPod() }
        }
        if resumeID == nil, !workspace.rentsCaptionServer, !confirmSwapOnly {
            guard await workspace.reviewSelectedTrainingLicence(), gpu === workspace else { return }
        }
        await admit(request)
    }

    func renderStart(_ approval: CockpitRentalApproval, resume: Bool, confirmSwapOnly: Bool = false) async {
        let controller = rental
        let receiptID = controller.receipt?.id
        let id = resume ? receiptID : nil
        if approval.profile.includesLTX {
            guard await gpu.reviewLicence(for: .renderRental, model: gpu.modelTable.row(id: "ltx-2.5")) else { return }
        }
        if approval.profile.includesH3 {
            guard await gpu.reviewRenderLicence() else { return }
        }
        guard controller === rental, controller.receipt?.id == receiptID else { return }
        let request = ComputeStart(
            render: true,
            confirmSwapOnly: confirmSwapOnly,
            resumeID: id,
            gpuLabel: approval.offer.name + " · Secure Cloud",
            rate: approval.offer.price,
            cap: approval.spendingLimit,
            idle: approval.idleMinutes, keepsRunning: approval.keepsRunningWhenIdle
        ) {
            _ = try await controller.verifiedOffer(approval, provider: controller.currentProvider())
        } start: {
            if resume {
                await controller.resumeRenderPod(approval)
            } else { await controller.createRenderPod(approval) }
        }
        await admit(request)
    }

    private static var quoteChanged: StudioError {
        .message("The GPU quote changed. Review the current price and limits before starting.")
    }

    func keepCurrentPod() {
        swap = nil
    }

    func switchPod() async {
        guard let decision = swap else { return }
        swap = nil
        await admit(decision.request, decision: decision)
    }

    private func admit(_ request: ComputeStart, decision: ComputeSwap? = nil) async {
        guard !isStarting, !stoppingAll, swap == nil else { return }
        isStarting = true
        refreshAwake()
        let work = Task { await self.executeStart(request, decision: decision) }
        admission = work
        await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        admission = nil
        isStarting = false
        refreshAwake()
    }

    func cancelAdmission() async {
        swap = nil
        admission?.cancel()
        await admission?.value
    }

    private func executeStart(_ request: ComputeStart, decision: ComputeSwap?) async {
        problem = nil
        do {
            guard request.rate.isFinite, request.rate > 0, request.cap.isFinite, request.cap > 0 else {
                throw StudioError.message("Choose a priced GPU and a positive spending cap.")
            }
            if let failure = store.failure { throw StudioError.message(failure) }
            guard store.records.pending == nil, !gpu.isStopping, !rental.stopRequested,
                  gpu.strayPods.isEmpty else { throw Self.recoveryRequired }
            let provider = try provider(forRender: request.render)
            let account = SavedPod.fingerprint((provider as? RunPodProvider)?.key ?? "")
            try await confirmOutstandingStop(provider, account: account)
            let active = try await activeLease(provider, account: account)
            if let active {
                if request.render, request.resumeID == nil, decision == nil, combinedRenderPod?.pod.id == active.id {
                    throw StudioError.message("This GPU already supports rendering. Run the queued take in Compute.")
                }
                let replacingProduction = !request.render && gpu.isProductionLease && gpu.needsTrainingImageSwap
                guard replacingProduction || active.render != request.render
                    || request.resumeID != nil && request.resumeID != active.id else {
                    throw StudioError.message("This GPU is already running. Use it or stop it in Compute.")
                }
                if let decision {
                    guard active.id == decision.oldID, decision.account == account else { throw Self.recoveryRequired }
                    try await request.verify()
                    try Task.checkCancellation()
                    try await stopForSwap(active, provider: provider, account: account)
                } else {
                    try Task.checkCancellation()
                    proposeSwap(active, request: request, account: account)
                    return
                }
            } else if decision != nil || request.confirmSwapOnly { throw Self.recoveryRequired }
            guard request.cap > store.records.replacementSpendFloor ?? 0 else {
                throw StudioError.message("The current spend has reached the replacement cap. Review the limits.")
            }
            guard try await activeLease(provider, account: account) == nil else { throw Self.recoveryRequired }
            try await request.verify()
            guard try SavedPod
                .fingerprint((self.provider(forRender: request.render) as? RunPodProvider)?.key ?? "") == account
            else { throw Self.recoveryRequired }
            try Task.checkCancellation()
            admittedAccount = account
            await request.start()
        } catch {
            if !(error is CancellationError) {
                StudioTelemetry.shared.record(.operationFailed(operation: .rental, error: .init(error)))
            }
            DevTrace.shared.failure("compute request", error)
            problem = error.localizedDescription
            if request.render {
                rental.showComputeProblem(error.localizedDescription)
            } else { gpu.failure = error.localizedDescription }
        }
    }

    private func proposeSwap(_ active: Active, request: ComputeStart, account: String) {
        let image = request.render ? "H3 Lab for rendering" : "the training image"
        let spend = active.render ? rental.receipt?.observedSpendUSD ?? 0 : gpu.estimatedPodCost
        let files = active.render ? rental.stopImpact : gpu.switchingFilesSentence
        let idle = request.keepsRunning ? "keep running when idle" : "idle stop after \(request.idle) min"
        let waiting = jobs.records.first { $0.state == .waiting && ($0.kind == .render) == request.render }
        let label = waiting.map { $0.title + " for " + $0.originName } ?? "This job"
        swap = ComputeSwap(
            message: "\(label) needs \(image). Current GPU spend: \(StudioMoney.format(spend)). "
                + files + " Replacement: \(request.gpuLabel), \(StudioMoney.format(request.rate))/h, "
                + "cap \(StudioMoney.format(request.cap)), \(idle). "
                + ComputePresentation.spendingNotice,
            oldID: active.id,
            account: account,
            request: request
        )
    }

    private func provider(forRender render: Bool) throws -> any GPUProvider {
        if render { return try rental.currentProvider() }
        guard let provider = gpu.provider else { throw StudioError.message("Configure your RunPod account first.") }
        return provider
    }

    private struct Active {
        let id: String
        let render: Bool
    }

    private static var recoveryRequired: StudioError {
        .message("Reconcile the existing rental in Compute before starting another GPU.")
    }

    private func activeLease(_ provider: any GPUProvider, account: String) async throws -> Active? {
        let found = try await ownedPods(provider)
        guard !found.contains(where: { $0.status == "ERROR" }) else { throw Self.recoveryRequired }
        let running = found.filter(\.mayBeBilling)
        guard store.records.recovery.isEmpty,
              !store.records.disks.contains(where: \.pod.isRunning),
              !store.records.discovered.contains(where: \.pod.isRunning) else { throw Self.recoveryRequired }
        let training = store.records.training?.pod.isRunning == true ? store.records.training?.pod : gpu.pod
        let render = rental.receipt
        guard running.count <= 1, render?.id != nil || !rental.mayBeBilling,
              !(training?.isRunning == true && rental.mayBeBilling) else { throw Self.recoveryRequired }
        if let training, training.isRunning {
            guard store.records.training?.runpodKey == account || gpu.saved?.runpodKey == account,
                  running.first?.id == training.id else { throw Self.recoveryRequired }
            return Active(id: training.id, render: false)
        }
        if let render, !render.stopped {
            guard render.account == account, let id = render.id,
                  running.first?.id == id else { throw Self.recoveryRequired }
            return Active(id: id, render: true)
        }
        guard running.isEmpty else {
            await gpu.reconcile()
            throw Self.recoveryRequired
        }
        return nil
    }

    func ownedPods(_ provider: any GPUProvider) async throws -> [RentedPod] {
        guard let runpod = provider as? RunPodProvider else { return try await provider.list() }
        let account = SavedPod.fingerprint(runpod.key)
        let records = store.records
        let trainingIDs = ([records.training].compactMap(\.self) + records.disks)
            .filter { $0.runpodKey == account || $0.runpodKey.isEmpty }.map(\.pod.id)
        let recoveredIDs = records.discovered.filter { $0.account == account }.map(\.pod.id)
        let known = Set(trainingIDs + recoveredIDs + [records.render]
            .compactMap { $0?.account == account ? $0?.id : nil })
        let entries = try await runpod.podPages(PodListEntry.self, requireComplete: true)
        return try entries.compactMap { entry in
            if let id = entry.id, known.contains(id) { return try entry.pod.get() }
            guard let name = entry.name else { throw Self.recoveryRequired }
            return PodNaming.isFromThisApp(name) || name.hasPrefix(CockpitPodRental.namePrefix) ? try entry.pod
                .get() : nil
        }
    }

    private func stopForSwap(_ active: Active, provider: any GPUProvider, account: String) async throws {
        guard !jobs.records.contains(where: { $0.podID == active.id && $0.state.occupiesGPU }),
              !gpu.isBusy,
              !gpu.isTraining else { throw StudioError.message("Let the current job finish before switching pods.") }
        if active.render {
            guard try await rental.idleForSwap(), rental.receipt?.id == active.id,
                  try SavedPod.fingerprint(rental.currentProvider().key) == account else { throw Self.recoveryRequired }
            try store.update { $0.awaitingStop = ComputeStop(
                account: account,
                id: active.id,
                spent: rental.receipt?.observedSpendUSD ?? 0
            ) }
            guard await rental.stop() else { throw Self.recoveryRequired }
        } else {
            guard let agent = gpu.agent,
                  try await !(agent.services()).contains(where: \.hasGPUWork)
            else { throw StudioError.message("Compute could not verify that the training services are idle.") }
            guard gpu.runpodKeyFingerprint == account, gpu.pod?.id == active.id else { throw Self.recoveryRequired }
            try gpu.requireNothingLostByStopping()
            try store.update { $0.awaitingStop = ComputeStop(
                account: account,
                id: active.id,
                spent: gpu.estimatedPodCost
            ) }
            await gpu.stopEverything(discardingPendingResult: true)
        }
        try await confirmOutstandingStop(provider, account: account)
    }

    func confirmOutstandingStop(_ provider: any GPUProvider, account: String) async throws {
        guard let expected = store.records.awaitingStop else { return }
        guard expected.account == account else { throw Self.recoveryRequired }
        let stopped = try await provider.status(id: expected.id)
        guard stopped.id == expected.id, stopped.status == "EXITED", store.records.awaitingStop == expected else {
            throw StudioError.message("RunPod has not confirmed that pod " + expected.id + " stopped.")
        }
        let training = gpu.saved.flatMap { $0.pod.id == expected.id ? $0 : nil }
        try jobs.confirmStopped(podID: expected.id, temporaryOutputs: training?.temporaryStorage == true)
        let trainingSpend = gpu.saved.flatMap { $0.pod.id == expected.id ? $0.accruedGPUCostUSD : nil }
        let renderSpend = rental.receipt.flatMap { $0.id == expected.id ? $0.observedSpendUSD : nil }
        try store.update {
            $0.replacementSpendFloor = max(expected.spent, trainingSpend ?? renderSpend ?? 0)
            $0.awaitingStop = nil
        }
    }
}

extension ComputeService {
    var hasUnidentifiedServerlessRender: Bool {
        jobs.records.contains { $0.isServerlessRender && $0.state == .unknown && $0.remoteID == nil }
    }

    /// Keep an unanswered submission in the queue across quit, without suggesting it can be collected.
    var savedRendersForClose: [UUID: String?]? {
        guard !buildingServerless, unconfirmedBuildStop == nil else { return nil }
        var ids: [UUID: String?] = [:]
        for row in jobs.records where row.isServerlessRender && row.state.occupiesGPU {
            let canKeep = row.remoteID?.isEmpty == false
                || (row.state == .unknown && row.remoteID == nil && row.serverlessExpiry != nil)
                || (row.state == .preparing && row.remoteID == nil)
            guard canKeep else { return nil }
            ids.updateValue(row.remoteID, forKey: row.id)
        }
        return ids
    }

    var hasServerlessWork: Bool {
        buildingServerless || unconfirmedBuildStop != nil || jobs.records
            .contains { $0.isServerlessRender && $0.state.occupiesGPU }
    }
}
