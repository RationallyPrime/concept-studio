import Foundation

struct CockpitRentalApproval {
    let offer: GPUOffer
    let spendingLimit: Double
    let idleMinutes: Int
    var keepsRunningWhenIdle = false
    var profile: CockpitRentalProfile = .h3Only

    var includeLTX: Bool {
        get { profile.includesLTX }
        set {
            if newValue {
                if profile == .h3Only { profile = .h3AndLTX }
            } else {
                profile = .h3Only
            }
        }
    }

    init(
        offer: GPUOffer,
        spendingLimit: Double,
        idleMinutes: Int,
        keepsRunningWhenIdle: Bool = false,
        profile: CockpitRentalProfile = .h3Only
    ) {
        self.offer = offer
        self.spendingLimit = spendingLimit
        self.idleMinutes = idleMinutes
        self.keepsRunningWhenIdle = keepsRunningWhenIdle
        self.profile = profile
    }

    init(
        offer: GPUOffer,
        spendingLimit: Double,
        idleMinutes: Int,
        keepsRunningWhenIdle: Bool = false,
        includeLTX: Bool
    ) {
        self.init(
            offer: offer,
            spendingLimit: spendingLimit,
            idleMinutes: idleMinutes,
            keepsRunningWhenIdle: keepsRunningWhenIdle,
            profile: includeLTX ? .h3AndLTX : .h3Only
        )
    }
}

extension CockpitPodRental {
    struct Receipt: Codable {
        let name: String
        let account: String
        let gpuID: String
        var approvedRate: Double
        var id: String?
        var stopped = false
        var connectOnReady = true
        var protection: CockpitPodProtection?
        var guardInstalled: Bool?
        var observedSpendUSD: Double?
        var idleSince: Date?
        var outputDiskGB: Int?
        var temporaryOutputs: Bool {
            outputDiskGB == 0
        }

        var resumeUnconfirmed: Bool?
        var stopAwaitingReadback: Bool?
        var lastProviderAt: Date?
        var lastAgentAt: Date?
        var templateID: String?
        var expectedImage: String?

        var resolvedProfile: CockpitRentalProfile {
            protection?.resolvedProfile ?? (expectedImage == nil ? .h3Only : .ltxOnly)
        }

        var resolvedTemplateID: String {
            templateID ?? CockpitPodInventory.templateID
        }
    }
}

extension CockpitPodRental.Receipt {
    mutating func accountForRunningTime(until now: Date) {
        guard let protection else { return }
        let elapsed = max(0, now.timeIntervalSince(protection.startsAt))
        observedSpendUSD = max(observedSpendUSD ?? 0, protection.minimumSpentUSD + elapsed * approvedRate / 3600)
    }
}

extension CockpitPodRental {
    var hourlyRate: Double? {
        pod.flatMap { $0.cost > 0 ? $0.cost : nil } ?? receipt?.approvedRate
    }

    var resumeOffer: GPUOffer? {
        inventory?.offers.first { $0.gpuID == receipt?.gpuID }
    }

    var endpoint: URL? {
        guard let id = receipt?.id, Self.validPodID(id) else { return nil }
        return RunPodProvider.proxyURL(podID: id, port: CockpitPodInventory.port)
    }

    func waitsForPod(at server: String) -> Bool {
        guard let url = URL(string: server.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        return (endpoint == url && (readyURL == nil || stopRequested)) || removedEndpoint == url
    }

    var status: String {
        guard let receipt else { return "" }
        let profile = receipt.resolvedProfile
        if receipt.id == nil { return "Waiting for RunPod to confirm the rental" }
        if receipt.temporaryOutputs, receipt.stopped {
            return pod?.status == "ERROR" ? "Pod failed · No saved disk" : "Stopped · No saved disk"
        }
        if pod?.status == "ERROR" { return "\(profile.podTitle) failed to start · Output storage retained" }
        if receipt.stopped { return "Stopped · Output storage retained" }
        if readyURL != nil {
            switch profile {
            case .h3Only: return "Running · H3 ready"
            case .h3AndLTX: return "Running · H3 and LTX-2.5 ready"
            case .ltxOnly: return "Running · LTX-2.5 ready"
            }
        }
        return pod?.status == "RUNNING" ? "Starting \(profile.podTitle)" : "Waiting for the cloud GPU"
    }

    func quote(_ offer: GPUOffer) -> CockpitRentalApproval {
        let selectedProfile: CockpitRentalProfile = if let receipt, receipt.stopped,
                                                       receipt.resolvedProfile == .ltxOnly {
            .ltxOnly
        } else {
            rentalProfile
        }
        return CockpitRentalApproval(
            offer: offer,
            spendingLimit: spendingLimit,
            idleMinutes: idleMinutes,
            keepsRunningWhenIdle: compute?.gpu.keepsRunningWhenIdle ?? false,
            profile: selectedProfile
        )
    }

    func approvedProtection(_ approval: CockpitRentalApproval) throws -> CockpitPodProtection {
        let rate = approval.offer.price
        let spendingLimit = approval.spendingLimit
        let idleMinutes = approval.idleMinutes
        let spent = max(receipt?.observedSpendUSD ?? 0, compute?.store.records.replacementSpendFloor ?? 0)
        guard spendingLimit.isFinite, spendingLimit > spent, rate.isFinite, rate > 0,
              (1 ... GPUWorkspace.maxWatchdogIdleMinutes).contains(idleMinutes) else {
            throw StudioError.message("Choose a spending cap above the amount already used and a valid idle interval.")
        }
        return CockpitPodProtection(
            spendingLimitUSD: spendingLimit,
            hourlyRateUSD: rate,
            idleMinutes: idleMinutes,
            startsAt: clock(),
            minimumSpentUSD: spent,
            controlNonce: UUID(),
            keepsRunningWhenIdle: approval.keepsRunningWhenIdle,
            includeLTX: approval.profile == .h3AndLTX ? true : nil,
            profile: approval.profile == .h3Only ? nil : approval.profile
        )
    }

    var protectionSummary: String {
        if startingName != nil {
            return "The approved start is in progress. GPU charges may begin after ConceptStudio closes."
        }
        guard let receipt, let policy = receipt.protection else {
            return "This earlier rental needs ConceptStudio open for spending and idle protection."
        }
        let limit = receipt.id.map { effectiveSpendingLimit(for: $0, policy: policy) } ?? policy.spendingLimitUSD
        let idle = policy.keepsRunningWhenIdle == true ? "Keep running when idle."
            : "Idle stop after " + String(policy.idleMinutes) + " min."
        let stop = pod?.stopDate.map { " RunPod stops it at \(RunPodTime.clock($0, now: clock())) at the latest." }
        let limits = "GPU cap " + StudioMoney.format(limit) + " · " + idle + (stop ?? "")
            + (stopTimeAttempt.problem.map { " " + $0 } ?? "")
        if let id = receipt.id, lastGuardStatus?.isArmed(for: id, protection: policy, now: clock()) == true {
            return limits + " The pod has confirmed these settings and can request a stop while the Mac is offline."
        }
        if receipt.guardInstalled == true {
            return limits + " Waiting for the pod to confirm protection. "
                + "If ConceptStudio quits now, GPU charges may continue."
        }
        return limits + " Keep ConceptStudio open and the Mac awake for this earlier rental. "
            + "Resuming from Cockpit installs offline protection."
    }
}

extension CockpitPodRental {
    func selectExistingServer(_ address: String, for run: H3CockpitRun) {
        if var pending = receipt, pending.connectOnReady {
            pending.connectOnReady = false
            do { try save(pending) } catch { reportProblem(error.localizedDescription, background: false) }
        }
        run.server = address
    }

    func connectWhenReady(_ run: H3CockpitRun, retryAfter: Duration = .seconds(5)) async {
        guard receipt?.resolvedProfile.includesH3 != false,
              let endpoint = readyURL?.absoluteString, let initialName = receipt?.name else { return }
        while !Task.isCancelled, readyURL?.absoluteString == endpoint, receipt?.name == initialName, !stopRequested,
              receipt?.connectOnReady == true || ((run.server.isEmpty || run.server == endpoint)
                  && run.connectedServer != endpoint) {
            await connect(run)
            if run.connectedServer == endpoint, receipt?.connectOnReady == false { return }
            do {
                try await Task.sleep(for: retryAfter)
            } catch { return }
        }
    }

    func connect(_ run: H3CockpitRun) async {
        guard receipt?.resolvedProfile.includesH3 != false,
              !stopRequested, let address = readyURL?.absoluteString, let name = receipt?.name,
              !run.working, !run.loadingServer,
              run.pendingServer == nil || run.pendingServer == address else { return }
        run.server = address
        let alreadyConnected = run.connectedServer == address
        if !alreadyConnected { await run.connect() }
        guard readyURL?.absoluteString == address, run.connectedServer == address,
              var receipt, receipt.name == name else { return }
        if !alreadyConnected, !run.hasPending, let profile = CockpitPodInventory.profile(for: receipt.gpuID),
           let field = run.field("50.profile"), run.value(for: field)?.stringValue != profile {
            run.setValue(.string(profile), for: field)
        }
        if receipt.connectOnReady {
            receipt.connectOnReady = false
            do {
                try save(receipt)
            } catch {
                reportProblem(error.localizedDescription, background: false)
            }
        }
    }
}

extension CockpitPodRental {
    func accountForRunningPod(_ current: RentedPod, receipt: inout Receipt, at now: Date) {
        if receipt.protection == nil {
            let started = RunPodTime.date(current.startedAt)
            receipt.protection = CockpitPodProtection(
                spendingLimitUSD: spendingLimit, hourlyRateUSD: receipt.approvedRate, idleMinutes: idleMinutes,
                startsAt: min(started ?? now, now)
            )
        }
        receipt.accountForRunningTime(until: now)
    }
}
