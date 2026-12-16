import SwiftUI

struct CockpitPodRentalButton: View {
    let session: StudioSession
    let run: H3CockpitRun
    @Binding var showsRental: Bool

    var body: some View {
        Button(session.cockpitPodRental?.receipt == nil ? "Rent H3 Cloud GPU…" : "H3 Cloud GPU…") {
            showsRental = true
        }
        .disabled(run.demo)
        .sheet(isPresented: $showsRental) {
            CockpitPodRentalSheet(rental: session.h3Rental(), run: run) {
                showsRental = false
                Task { await session.h3Rental().connect(run) }
            }
        }
        .onChange(of: session.compute.swap?.id) { _, id in if id != nil { showsRental = false } }
        .onChange(of: session.cockpitPodRental?.removedEndpoint, initial: true) { _, endpoint in
            if let endpoint { run.disconnectRemovedEndpoint(endpoint) }
        }
        .task(id: session.cockpitPodRental?.readyURL) {
            guard !run.demo else { return }
            await session.h3Rental().connectWhenReady(run)
        }
    }
}

struct CockpitPodRentalSheet: View {
    @Bindable var rental: CockpitPodRental
    let run: H3CockpitRun?
    let showOffers: Bool
    let finish: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var approval: CockpitRentalApproval?
    @State private var confirmingStop = false
    @State private var confirmingRemoval = false
    @State private var removalPodID: String?
    @State private var removalOutputs: [String] = []

    init(
        rental: CockpitPodRental,
        run: H3CockpitRun? = nil,
        showOffers: Bool = false,
        finish: @escaping () -> Void = {}
    ) {
        self.rental = rental
        self.run = run
        self.showOffers = showOffers || run != nil
        self.finish = finish
    }

    private var activeProfile: CockpitRentalProfile {
        if let receipt = rental.receipt { return receipt.resolvedProfile }
        return rental.rentalProfile
    }

    private var availableProfiles: [CockpitRentalProfile] {
        guard let receipt = rental.receipt, receipt.stopped else { return CockpitRentalProfile.allCases }
        return receipt.resolvedProfile == .ltxOnly ? [.ltxOnly] : [.h3Only, .h3AndLTX]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(rental.inventory?.template.name ?? "\(activeProfile.podTitle) on RunPod")
                    .font(.title2.weight(.semibold))
                Spacer()
                Link("RunPod console", destination: URL(string: "https://www.runpod.io/console/pods")!)
                    .foregroundStyle(StudioStyle.accent)
            }
            if activeProfile.includesH3, let licence = ModelTable.shared.nativeRecipeRow(.minimaxH3)?.firstUseLicence {
                DisclosureGroup("H3 model licence") { ModelLicenceNotice(licence: licence) }
            }
            if showOffers, rental.receipt == nil || rental.receipt?.stopped == true {
                Picker("Render weights", selection: $rental.rentalProfile) {
                    ForEach(availableProfiles, id: \.self) { profile in
                        Text(profile.title).tag(profile)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(rental.action != nil)
                if rental.rentalProfile.includesLTX {
                    LTXRenderAccess()
                    Text(
                        (rental.rentalProfile == .ltxOnly
                            ? "Downloads LTX-2.5 weights only (39.71 GB · no H3 downloads). "
                            : "Adds LTX-2.5 Clip weights (39.71 GB) alongside H3. ")
                            + "Before booting, ConceptStudio checks that the RunPod template declares "
                            + "\(CockpitPodProtection.hubTokenFallback); it cannot verify remote LTX-2.5 access on "
                            + "Hugging Face until the pod downloads the weights. Signing in to ConceptStudio alone "
                            + "does not grant it. GPU billing starts during setup, including downloads."
                    )
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    LabeledContent("GPU spending cap (USD)") {
                        TextField("USD", value: $rental.spendingLimit, format: .number)
                            .textFieldStyle(.roundedBorder).frame(width: 74)
                    }
                    Stepper(
                        "Idle stop after \(rental.idleMinutes) min",
                        value: $rental.idleMinutes,
                        in: 1 ... GPUWorkspace.maxWatchdogIdleMinutes
                    )
                }
            }
            if let receipt = rental.receipt {
                if let spent = receipt.observedSpendUSD { Text("Estimated GPU spend " + StudioMoney.format(spent)) }
                Text(rental.protectionSummary).font(.callout).foregroundStyle(.secondary)
                rentalStatus(receipt)
            } else if showOffers {
                offerList
            }
            if let action = rental.stopRequested ? "Stopping \(activeProfile.podTitle)…" : rental.action {
                ProgressView(action).controlSize(.small)
            }
            if let notice = rental.recoveryNotice {
                Label(notice, systemImage: "checkmark.circle").foregroundStyle(.secondary)
            }
            if let problem = rental.problem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                if problem == "Add your RunPod key in Settings." {
                    RunPodAccountPrompt(message: nil)
                }
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).disabled(rental.stopRequested)
            }
        }
        .interactiveDismissDisabled(rental.stopRequested)
        .padding(22)
        .frame(minWidth: 500, idealWidth: 560, maxWidth: 610)
        .task {
            if showOffers, rental.receipt == nil || rental.receipt?.stopped == true {
                await rental.refreshOffers()
            } else {
                await rental.refresh(userInitiated: true)
            }
        }
        .onChange(of: rental.rentalProfile) { _, _ in
            guard showOffers, rental.receipt == nil else { return }
            Task { await rental.refreshOffers() }
        }
        .alert(
            approval?.profile == .ltxOnly ? "Approve LTX-2.5 GPU rate?" : "Approve H3 GPU rate?",
            isPresented: Binding(get: { approval != nil }, set: { if !$0 { approval = nil } }),
            presenting: approval
        ) { quoted in
            Button(rental.receipt == nil ? "Rent GPU" : "Resume pod") {
                let isNew = rental.receipt == nil
                Task {
                    if isNew {
                        await rental.rent(quoted)
                    } else {
                        await rental.resume(quoted)
                    }
                    if rental.problem == nil, rental.mayBeBilling { finish() }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { quoted in
            Text(Self.approvalMessage(for: quoted, temporaryOutputs: rental.receipt?.temporaryOutputs ?? true))
        }
        .alert("Stop the \(activeProfile.podTitle) pod?", isPresented: $confirmingStop) {
            Button("Stop pod") { Task { await rental.stop() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                rental.receipt?.temporaryOutputs == true
                    ? "Stopping interrupts work and erases anything still on the pod. Wait for downloads to finish."
                    : "Stopping interrupts work and keeps the pod’s output disk."
            )
        }
        .alert("Remove the stopped \(activeProfile.podTitle) pod?", isPresented: $confirmingRemoval) {
            Button(
                rental.receipt?.temporaryOutputs == true ? "Remove pod" : "Remove pod and disk",
                role: .destructive
            ) {
                Task { await rental.remove(approvedOutputs: Set(removalOutputs), podID: removalPodID) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                rental.receipt?.temporaryOutputs == true
                    ? "This removes the stopped pod. Files on your Mac stay in your project."
                    : "RunPod will permanently delete the pod and its output disk. "
                    + "Download everything you need before continuing. Files saved on your Mac stay in your project."
                    +
                    (removalOutputs.isEmpty ? "" : "\n\nOutstanding outputs: " + removalOutputs
                        .joined(separator: ", "))
            )
        }
    }

    static func approvalMessage(for quoted: CockpitRentalApproval, temporaryOutputs: Bool = true) -> String {
        let weightsNote = switch quoted.profile {
        case .h3Only: ""
        case .h3AndLTX: "Includes LTX-2.5 weights (39.71 GB). "
        case .ltxOnly: "LTX-2.5 weights only (39.71 GB · no H3 downloads). "
        }
        return "\(quoted.offer.name) · \(StudioMoney.perHour(quoted.offer.price)) in Secure Cloud. "
            + "GPU cap \(StudioMoney.format(quoted.spendingLimit)). "
            + (quoted.keepsRunningWhenIdle
                ? "Keep running when idle. "
                : "Idle stop after \(quoted.idleMinutes) minutes. ")
            + weightsNote
            + "GPU billing starts during boot. "
            + (temporaryOutputs
                ? "Takes download to your Mac. Stopping erases files still on the pod. "
                : "RunPod bills storage separately, including while stopped. ") + ComputePresentation.spendingNotice
    }

    private var offerList: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(
                rental.rentalProfile == .ltxOnly
                    ? "Rent one Secure Cloud GPU to boot the guarded LTX-2.5 renderer without H3 weights. "
                    + "Stop the pod when you’re done."
                    : "Rent one Secure Cloud GPU to boot the H3 Lab ComfyUI kit. Stop the pod when you’re done."
            )
            if let inventory = rental.inventory {
                Text("\(inventory.template.disk) GB temporary disk · Download before stopping")
                    .foregroundStyle(.secondary)
                if inventory.offers.isEmpty {
                    Text("No compatible CUDA 13.0 Secure Cloud GPUs are currently in stock.")
                        .foregroundStyle(.secondary)
                }
                ForEach(inventory.offers) { offer in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(offer.name).fontWeight(.medium)
                            Text("\(offer.memory) GB VRAM").foregroundStyle(.secondary)
                            if offer.gpuID == CockpitPodInventory.compactGPU {
                                Text("Uses the 32 GB profile. Large or BF16 takes can exceed its memory.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Button(StudioMoney.perHour(offer.price)) { approval = rental.quote(offer) }
                            .accessibilityLabel("Review \(offer.name) at \(StudioMoney.perHour(offer.price))")
                            .disabled(rental.action != nil || run?.hasPending == true)
                    }
                }
            }
            if run?.hasPending == true {
                Text("Collect the pending take on its original ComfyUI server before renting another pod.")
                    .foregroundStyle(.secondary)
            }
            Button("Refresh GPU offers") { Task { await rental.refreshOffers() } }
                .disabled(rental.action != nil)
        }
    }

    private func rentalStatus(_ receipt: CockpitPodRental.Receipt) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(rental.status).fontWeight(.medium)
            Text(receipt.gpuID + (rental.hourlyRate.map { " · \(StudioMoney.perHour($0))" } ?? ""))
                .foregroundStyle(.secondary)
            if let id = receipt.id {
                Text("Pod ID \(id)").textSelection(.enabled).foregroundStyle(.secondary)
            } else {
                Text(receipt.name).textSelection(.enabled).foregroundStyle(.secondary)
                Text("Recover rental looks up this name using the original RunPod key.")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("Check status") { Task { await rental.refresh(userInitiated: true) } }
                    .disabled(rental.action != nil)
                if receipt.id == nil {
                    Button("Recover rental") { Task {
                        await rental.recoverUnconfirmedRental()
                        if showOffers, rental.receipt == nil { await rental.refreshOffers() }
                    } }.disabled(rental.action != nil)
                }
                if receipt.stopped {
                    if showOffers {
                        if let offer = rental.resumeOffer {
                            Button("Review resume price…") { approval = rental.quote(offer) }
                                .disabled(rental.action != nil)
                        } else {
                            Button("Check resume price") { Task { await rental.refreshOffers() } }
                                .disabled(rental.action != nil)
                        }
                    }
                    Button("Remove pod…") {
                        removalPodID = receipt.id
                        removalOutputs = rental.uncollectedOutputs
                        confirmingRemoval = true
                    }.disabled(rental.action != nil)
                } else {
                    if let run, rental.readyURL != nil {
                        Button("Connect Cockpit") { finish() }
                            .disabled(run
                                .working ||
                                (run.pendingServer != nil && run.pendingServer != rental.readyURL?.absoluteString))
                    }
                    Button("Stop pod…") { confirmingStop = true }.disabled(!rental.canRequestStop)
                }
            }
        }
    }
}
