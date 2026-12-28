import SwiftUI

struct ComputeView: View {
    @Bindable var session: StudioSession
    var trainingStep: StudioStep?
    @State private var showTrainingControls = false
    @State private var openLimits = false
    @State private var extendingPod: String?

    var body: some View {
        if let demoStep = session.demoComputeStep {
            VStack(alignment: .leading, spacing: 14) {
                if trainingStep == nil { heading }
                GPUJourneyView(session: session, step: trainingStep ?? demoStep, showsSpendControls: false)
            }
            .padding(.horizontal, 26).padding(.vertical, 18)
            .instantPrintGround()
        } else if !session.demoMode {
            liveCompute
        }
    }

    private var heading: some View {
        Text("Compute").font(.system(size: 24, weight: .bold)).accessibilityAddTraits(.isHeader)
    }

    private var liveCompute: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Inside a training journey the title strip already names the screen (Cloud GPU, Monitor) and the
            // footer names the project, so the Compute heading appears only on the Compute page itself.
            if trainingStep == nil {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        heading
                        Text("One rented GPU at a time, shared by training and rendering. "
                            + "This is what it is doing and what it has cost.")
                            .foregroundStyle(StudioStyle.supportingText)
                    }
                    Spacer()
                    if !session.hasOpenFolder {
                        Button("Back to Launcher") { session.workspace = .training }.keyboardShortcut(.cancelAction)
                    }
                }
            }
            if let problem = session.compute.store.failure ?? session.compute.problem {
                StudioNotice(problem, symbol: "exclamationmark.triangle")
            }
            if trainingStep != nil || showTrainingControls {
                if showTrainingControls {
                    Button("All jobs", systemImage: "chevron.backward") { showTrainingControls = false }
                }
                if let folder = session.project?.directory, trainingStep != nil {
                    ComputeJobsView(session: session, folder: folder)
                        .task(id: folder) {
                            do { try session.compute.jobs.planTraining(in: folder) } catch {
                                session.errorMessage = error.localizedDescription
                            }
                        }
                }
                GPUJourneyView(
                    session: session,
                    step: trainingStep ?? .pods,
                    showsSpendControls: false,
                    opensLimits: openLimits
                )
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        if !session.gpu.hasProvider {
                            if session.gpu.hasRunningPod || session.compute.rental.mayBeBilling {
                                RunPodAccountPrompt(message: "This rental may still be billing. Restore its RunPod API "
                                    + "key in Settings to check its status or stop it.")
                            } else {
                                RunPodAccountPrompt()
                            }
                        }
                        TimelineView(.periodic(from: .now, by: 5)) { context in
                            summary(session.compute.presentation(at: context.date))
                        }
                        recovery
                        ComputeJobsView(session: session)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 12)
                }
            }
        }
        .padding(.horizontal, 26).padding(.vertical, 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .instantPrintGround()
        .alert("Extend the idle stop?", isPresented: Binding(
            get: { extendingPod != nil }, set: { if !$0 { extendingPod = nil } }
        ), presenting: extendingPod) { podID in
            Button("Cancel", role: .cancel) {}.keyboardShortcut(.defaultAction)
            Button("Keep 30 min longer") {
                let gpu = session.gpu
                guard gpu.pod?.id == podID, session.compute.presentation(at: .now).state == .idle,
                      !gpu.keepsRunningWhenIdle,
                      gpu.idleMinutes <= GPUWorkspace.maxWatchdogIdleMinutes - 30 else { return }
                gpu.idleMinutes += 30
            }
        } message: { _ in
            Text(
                "Change idle stop from \(session.gpu.idleMinutes) to \(session.gpu.idleMinutes + 30) minutes, "
                    + "including after later jobs. The spending cap still applies."
            )
        }
        .task {
            if session.gpuKeysLoadedFor !== session.gpu {
                session.configureGPU()
                session.gpuKeysLoadedFor = session.gpu
            }
            if session.gpu.hasProvider, session.gpu.offers.isEmpty { await session.gpu.refreshOffers() }
        }
        .sheet(isPresented: $session.showRenderQuote) {
            CockpitPodRentalSheet(rental: session.compute.rental, run: session.cockpit, showOffers: true) {
                session.showRenderQuote = false
                if let run = session.cockpit { Task { await session.compute.rental.connect(run) } }
            }
            .onChange(of: session.compute.swap?.id) { _, id in if id != nil { session.showRenderQuote = false } }
        }
    }

    private func summary(_ status: ComputePresentation) -> some View {
        HStack(alignment: .top, spacing: 26) {
            VStack(alignment: .leading, spacing: 8) {
                Label {
                    Text(status.state.rawValue).font(.title3.bold())
                } icon: { ComputeStateDot(state: status.state) }
                Text(status.detail).font(.callout).foregroundStyle(StudioStyle.supportingText)
                if let name = status.gpuName { LabeledContent("GPU", value: name) }
                if let id = status.podID, session.gpu.pod?.id == id,
                   let services = session.gpu.serviceInventory {
                    let installed = installedServices(services)
                    if !installed.isEmpty { LabeledContent("Installed services", value: installed) }
                    if let next = session.compute.jobs.records.first(where: { $0.state == .waiting }) {
                        LabeledContent("Next job", value: next.title + " · " + next.originName)
                    }
                }
                if let rate = status.rate {
                    LabeledContent(
                        status.state == .stopped ? "Last GPU price" : "Price",
                        value: StudioMoney.perHour(rate)
                    )
                }
                if let start = status.started {
                    LabeledContent("Started", value: start.formatted(date: .abbreviated, time: .shortened))
                }
                if let contact = status.agentAt {
                    LabeledContent("Pod agent") { Text(contact, style: .relative) }
                } else if session.hasStoppableCloudWork {
                    LabeledContent("Pod agent", value: "Awaiting report")
                }
                rentalDetails(status)
                rentalActions(status)
            }.frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .leading, spacing: 8) {
                Text("Estimated rental cost").font(.headline).accessibilityAddTraits(.isHeader)
                if let spent = status.spent, let text = status.spendText {
                    HStack(alignment: .firstTextBaseline) {
                        Text(text).font(.title.bold()).monospacedDigit()
                        if let cap = status.cap { Text("of \(StudioMoney.format(cap)) limit").font(.callout) }
                    }
                    if let cap = status.cap, cap > 0 {
                        ProgressView(value: min(max(0, spent), cap), total: cap).tint(StudioStyle.accent)
                            .accessibilityLabel("Estimated rental cost against limit")
                    }
                } else {
                    Text(status.state == .none ? "No rental charges" : "Awaiting spend report")
                        .foregroundStyle(StudioStyle.supportingText)
                }
                if let policy = status.idlePolicy { LabeledContent("Idle stop", value: policy) }
                LabeledContent("This month", value: monthSpend)
                retainedStorage
                RefPackServerlessEndpointSection(session: session) { session.errorMessage = $0 }
                Text(ComputePresentation.spendingNotice)
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    if session.compute.rental.mayBeBilling { session.showRenderQuote = true } else {
                        openLimits = true
                        showTrainingControls = true
                    }
                } label: {
                    Text(session.compute.rental.mayBeBilling ? "View rental limits" : "Change limits").underline()
                }
                .buttonStyle(.plain)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.labeledContentStyle(ComputeFactStyle())
    }

    private func rentalDetails(_ status: ComputePresentation) -> some View {
        DisclosureGroup("Rental details") {
            if let cap = status.cap, let spent = status.spent {
                LabeledContent("Remaining budget", value: StudioMoney.format(max(0, cap - spent)))
            }
            if status.state == .none || status.state == .queued, session.gpu.quotedHourlyRate > 0 {
                LabeledContent("Training GPU quote", value: StudioMoney.perHour(session.gpu.quotedHourlyRate))
            }
            if let id = status.podID { LabeledContent("Pod ID", value: id).textSelection(.enabled) }
            if let observed = status.providerAt {
                LabeledContent("RunPod") { Text(observed, style: .relative) }
            }
            if let protection = status.protection {
                Text(protection).font(.caption).foregroundStyle(StudioStyle.supportingText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("Check status", systemImage: "arrow.clockwise") { Task { await session.compute.reconcile() }
            }
        }
    }

    private func installedServices(_ inventory: [AgentService]) -> String {
        inventory.filter { $0.available == true }.map { service in
            if service.name == "comfy", service.capabilities?.contains("finishing") == true {
                return "ComfyUI rendering and finishing"
            }
            return GPUWorkspace.serviceTitles[service.name] ?? service.name
        }.joined(separator: ", ")
    }

    private var monthSpend: String {
        let records = session.compute.jobs.records.filter {
            guard let end = $0.finishedAt else { return false }
            return Calendar.current.isDate(end, equalTo: .now, toGranularity: .month)
        }
        guard !records.isEmpty else { return "No finished jobs yet" }
        let costs = records.compactMap(\.cost)
        guard !costs.isEmpty else { return "Costs unavailable for finished jobs" }
        let amount = StudioMoney.format(costs.reduce(0, +))
        if costs.count < records.count { return "\(amount) for \(costs.count) of \(records.count) finished jobs" }
        return amount + (records.count == 1 ? " for one finished job" : " for \(records.count) finished jobs")
    }

    private func rentalActions(_ status: ComputePresentation) -> some View {
        HStack {
            if status.state == .idle {
                if status.podID == session.gpu.pod?.id {
                    Button("Keep 30 min longer") { extendingPod = status.podID }
                        .disabled(session.gpu.keepsRunningWhenIdle ||
                            session.gpu.idleMinutes > GPUWorkspace.maxWatchdogIdleMinutes - 30)
                        .help("Extend this GPU’s idle interval by 30 minutes.")
                } else {
                    Button("Idle limit fixed at rental") {}
                        .disabled(true)
                        .help("H3 Lab fixes its idle limit when the pod is rented.")
                }
            }
            if session.gpu.hasRunningPod, !session.demoMode, session.compute.hasServerlessWork {
                Button("Stop training pod") { session.requestStopTrainingPod() }
                    .disabled(session.gpu.isStopping || session.compute.stoppingAll)
                    .help("Stop only the training pod and leave serverless renders running.")
            }
            Menu("Change GPU…") {
                Button("Training GPU…") {
                    openLimits = false
                    showTrainingControls = true
                }
                Button("H3 render GPU…") { session.showRenderQuote = true }
            }.fixedSize()
        }
    }

    @ViewBuilder private var recovery: some View {
        let rental = session.compute.rental
        let gpu = session.gpu
        if !gpu.strayPods.isEmpty || !session.compute.unlistedRecovery
            .isEmpty || (gpu.hasRunningPod && rental.mayBeBilling)
            || session.compute.pendingTrainingName != nil || (rental.mayBeBilling && rental.receipt?.id == nil) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Rental recovery").font(.headline).accessibilityAddTraits(.isHeader)
                if let pending = session.compute.pendingTrainingName {
                    Text("\(pending) · confirming whether RunPod created this pod").textSelection(.enabled)
                    Button("Recover training rental") { Task { await session.compute.recoverPendingTraining() } }
                        .disabled(session.compute.isStarting)
                }
                if let pod = gpu.pod, gpu.hasRunningPod {
                    recoveryRow(pod.name ?? "Training GPU", id: pod.id, rate: pod.cost) {
                        await gpu.stopEverything()
                        if gpu.hasRunningPod { session.errorMessage = gpu.message }
                    }
                }
                if let receipt = rental.receipt, rental.mayBeBilling {
                    if let id = receipt.id {
                        recoveryRow("H3 Lab", id: id, rate: receipt.approvedRate) {
                            await session.stopRecoveredRender(podID: id)
                        }
                    } else {
                        Text(receipt.name).textSelection(.enabled)
                        Button("Recover H3 rental") { Task { await rental.recoverUnconfirmedRental() } }
                    }
                }
                ForEach(session.compute.unlistedRecovery) { lease in
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(lease.pod.name ?? lease.pod.id) · \(StudioMoney.perHour(lease.pod.cost))")
                        Text("Pod \(lease.pod.id) · account \(lease.account)").textSelection(.enabled)
                        Text("Restore this RunPod account in Settings and check status to stop the pod.")
                            .font(.caption).foregroundStyle(StudioStyle.supportingText)
                    }
                }
                ForEach(gpu.strayPods) { pod in
                    recoveryRow(pod.name ?? "Recovered pod", id: pod.id, rate: pod.cost) {
                        await gpu.stopStrayPod(id: pod.id)
                        if gpu.strayPods.contains(where: { $0.id == pod.id }) { session.errorMessage = gpu.message }
                    }
                }
            }
        }
    }

    private func recoveryRow(
        _ name: String,
        id: String,
        rate: Double,
        stop: @escaping @MainActor () async -> Void
    ) -> some View {
        HStack {
            Text(name).fontWeight(.semibold)
            Text(id).textSelection(.enabled)
            Text(StudioMoney.perHour(rate))
            Spacer()
            Button("Stop") { Task { await stop() } }.accessibilityLabel("Stop \(name), pod \(id)")
        }
    }

    @ViewBuilder private var retainedStorage: some View {
        let gpu = session.gpu
        let current = gpu.saved.flatMap { $0.pod.status == "EXITED" ? $0 : nil }
        let disks = (gpu.keptPods.filter { $0.pod.id != current?.pod.id } + [current].compactMap(\.self))
            .filter { $0.temporaryStorage != true }
        let recovered = session.compute.store.records.discovered
            .filter { $0.pod.status == "EXITED" && $0.pod.keepsNoFiles != true }
        let renderDisk = session.compute.rental.receipt.flatMap { $0.stopped && !$0.temporaryOutputs ? $0 : nil }
        if !disks.isEmpty || !recovered.isEmpty || renderDisk != nil {
            VStack(alignment: .leading, spacing: 8) {
                Text("Stored disks").font(.headline).accessibilityAddTraits(.isHeader)
                ForEach(recovered) { lease in
                    LabeledContent(lease.pod.id, value: "Recovered disk · storage price unavailable")
                        .textSelection(.enabled)
                }
                ForEach(disks, id: \.pod.id) { disk in
                    LabeledContent(disk.pod.id, value: gpu.keptStorageCost(disk)).textSelection(.enabled)
                    Text(gpu.keptContents(disk)).font(.caption).foregroundStyle(StudioStyle.supportingText)
                }
                if let disk = renderDisk {
                    LabeledContent(disk.id ?? disk.name, value: session.compute.renderStorageCost)
                        .textSelection(.enabled)
                }
            }
        } else { LabeledContent("Stored disks", value: "None recorded") }
    }
}

private struct ComputeFactStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            configuration.label.frame(width: 126, alignment: .leading).foregroundStyle(.secondary)
            configuration.content
        }.font(.system(size: 13))
    }
}

struct ComputeSwapAlert: ViewModifier {
    let compute: ComputeService

    func body(content: Content) -> some View {
        content.alert(
            "Switch pod?",
            isPresented: Binding(get: { compute.swap != nil }, set: { _ in }),
            presenting: compute.swap
        ) { _ in
            Button("Keep current pod", role: .cancel) { compute.keepCurrentPod() }.keyboardShortcut(.defaultAction)
            Button("Switch pod") { Task { await compute.switchPod() } }
        } message: { swap in Text(swap.message) }
    }
}
