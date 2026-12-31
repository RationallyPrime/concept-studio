import ConceptCore
import Foundation

/// The account and exact request name are recorded before create, including when its reply is lost.
/// An uncertain rental is recovered by name before the app can submit another billable request.
@MainActor @Observable
final class CockpitPodRental {
    @ObservationIgnored weak var compute: ComputeService?
    static let namePrefix = "ConceptStudioCockpit-"
    static let storageKey = "ConceptStudio.cockpitPodRental"

    private let preferences: UserDefaults
    private let credentials: () throws -> String
    private let transport: any HTTPTransport
    var spendingLimit = GPUWorkspace.defaultRentalBudget
    var idleMinutes = GPUWorkspace.defaultIdleMinutes
    var rentalProfile: CockpitRentalProfile = .h3Only
    var ltxTemplate: CockpitPodInventory.ApprovedLTXTemplate? = CockpitPodInventory.acceptedLTXTemplate
    var includeLTX: Bool {
        get { rentalProfile.includesLTX }
        set {
            if newValue {
                if rentalProfile == .h3Only { rentalProfile = .h3AndLTX }
            } else {
                rentalProfile = .h3Only
            }
        }
    }

    private(set) var lastGuardStatus: CockpitPodGuardStatus? {
        didSet {
            guard let lastGuardStatus, let id = lastGuardStatus.runningPromptID else { return }
            do { try compute?.jobs.observeActive(podID: lastGuardStatus.podID, remoteID: id, kind: .render) } catch {
                compute?.problem = error.localizedDescription
            }
        }
    }

    @ObservationIgnored private let fallbackAwake = SleepAssertion.system()
    @ObservationIgnored private var monitor: Task<Void, Never>?
    let clock: @Sendable () -> Date
    private let guardStatus: @Sendable (URL, CockpitPodProtection) async -> CockpitPodGuardStatus?
    private let queuedWork: @Sendable (URL) async -> Bool?
    private let isReady: @Sendable (URL, CockpitRentalProfile) async -> Bool
    private(set) var receipt: Receipt?
    private(set) var pod: RentedPod?
    var stopTimeAttempt = StopTimeAttempt()
    private(set) var inventory: CockpitPodInventory?
    private(set) var readyURL: URL?
    private(set) var removedEndpoint: URL?
    private(set) var action: String?
    private(set) var problem: String?
    @ObservationIgnored private var keepProblemOnRefresh = false
    private(set) var recoveryNotice: String?
    private(set) var startingName: String?
    @ObservationIgnored private var statusTask: Task<Void, Never>?
    private(set) var stopRequested = false
    private var unreadableReceipt = false

    init(
        preferences: UserDefaults, credentials: @escaping () throws -> String, transport: any HTTPTransport,
        clock: @escaping @Sendable () -> Date = { Date() },
        guardStatus: @escaping @Sendable (URL, CockpitPodProtection) async -> CockpitPodGuardStatus? = { url, _ in
            try? await CockpitComfyClient(baseURL: url).podGuardStatus()
        },
        queuedWork: @escaping @Sendable (URL) async -> Bool? = { url in
            try? await CockpitComfyClient(baseURL: url).hasQueuedWork()
        },
        isReady: (@Sendable (URL) async -> Bool)? = nil,
        isReadyForProfile: (@Sendable (URL, CockpitRentalProfile) async -> Bool)? = nil
    ) {
        self.preferences = preferences
        self.credentials = credentials
        self.transport = transport
        if let isReadyForProfile {
            self.isReady = isReadyForProfile
        } else if let isReady {
            self.isReady = { url, _ in await isReady(url) }
        } else {
            self.isReady = { url, profile in
                guard let client = try? CockpitComfyClient(baseURL: url) else { return false }
                return await (try? client.isReady(for: profile)) == true
            }
        }
        self.clock = clock
        self.queuedWork = queuedWork
        self.guardStatus = guardStatus
        if let data = preferences.data(forKey: Self.storageKey) {
            do {
                try restore(JSONDecoder().decode(Receipt.self, from: data))
            } catch {
                unreadableReceipt = true
                problem = "The saved H3 rental could not be read. Check your pods in RunPod."
            }
        }
    }

    deinit { monitor?.cancel() }

    var mayBeBilling: Bool {
        unreadableReceipt || startingName != nil || receipt?.stopped == false
    }

    var canRequestStop: Bool {
        !stopRequested && (action == nil || statusTask != nil)
    }

    func refreshOffers() async {
        await perform("Checking Secure Cloud GPUs…") { provider in
            inventory = nil
            let target = try targetTemplateForOffers()
            inventory = try await provider.cockpitInventory(
                for: target.profile, templateID: target.templateID, expectedImage: target.expectedImage
            )
        }
    }

    func createRenderPod(_ approval: CockpitRentalApproval) async {
        let quoted = approval.offer
        guard receipt == nil, !unreadableReceipt else { return }
        await perform("Renting \(approval.profile.podTitle)…") { provider in
            recoveryNotice = nil
            let name = Self.namePrefix + UUID().uuidString.lowercased()
            startingName = name
            defer { startingName = nil }
            let verified = try await verifiedOffer(approval, provider: provider)
            try Task.checkCancellation()
            let policy = try approvedProtection(approval)
            guard let available = inventory, available.profile == approval.profile else {
                throw StudioError.message("Refresh the GPU offers.")
            }
            try save(Receipt(
                name: name, account: SavedPod.fingerprint(provider.key), gpuID: verified.gpuID,
                approvedRate: quoted.price, protection: policy, guardInstalled: true,
                outputDiskGB: 0, templateID: available.templateID,
                expectedImage: available.expectedImage
            ))
            do {
                let rented = try await provider.createCockpitPod(
                    name: name, gpuID: verified.gpuID, protection: policy,
                    template: available.template, templateID: available.templateID,
                    expectedImage: available.expectedImage, stopAt: policy.stopTime(at: clock()).date
                )
                try await confirm(rented, provider: provider)
            } catch let rejection as CockpitPodRejection {
                try save(nil)
                throw rejection
            }
        }
    }

    func refresh(userInitiated: Bool = false) async {
        guard receipt != nil, action == nil, statusTask == nil, !stopRequested else { return }
        let task = Task<Void, Never> {
            await perform("Checking H3 Lab…", background: !userInitiated) { provider in
                try await reconcile(provider, clearMissingRental: false)
            }
        }
        statusTask = task
        await task.value
        statusTask = nil
    }

    func recoverUnconfirmedRental() async {
        guard receipt != nil, receipt?.id == nil else { return }
        await perform("Recovering H3 rental…", reportBusy: true) { provider in
            try await reconcile(provider, clearMissingRental: true)
        }
    }

    func resumeRenderPod(_ approval: CockpitRentalApproval) async {
        let quoted = approval.offer
        guard let receipt, receipt.stopped, let id = receipt.id, receipt.gpuID == quoted.gpuID else { return }
        await perform("Starting \(approval.profile.podTitle)…") { provider in
            startingName = receipt.name
            defer { startingName = nil }
            guard let stopped = try await provider.cockpitPod(id: id) else { try save(nil); return }
            _ = try match(stopped)
            guard Self.retainsStoppedDisk(stopped) else { try await confirm(stopped, provider: provider); return }
            _ = try await verifiedOffer(approval, provider: provider, stoppedPod: stopped)
            try Task.checkCancellation()
            let policy = try approvedProtection(approval)
            guard let available = inventory, available.profile == approval.profile else {
                throw StudioError.message("Refresh the GPU offers.")
            }
            try await provider.prepareCockpitPodResume(
                id: id, protection: policy, template: available.template, expectedImage: available.expectedImage,
                temporaryOutputs: receipt.temporaryOutputs
            )
            var starting = receipt
            starting.protection = policy
            starting.guardInstalled = true
            starting.lastAgentAt = nil
            starting.lastProviderAt = nil
            starting.idleSince = nil
            lastGuardStatus = nil
            starting.stopped = false
            starting.resumeUnconfirmed = compute == nil ? nil : true
            starting.approvedRate = quoted.price
            starting.connectOnReady = true
            try save(starting)
            pod = nil
            let updated: RentedPod?
            do { updated = try await provider.start(id: id, stopAt: policy.stopTime(at: clock()).date) } catch
                where GPUWorkspace.hostHasNoFreeGPU(error) {
                try await settleRefusedResume(of: receipt, id: id, provider: provider, error: error)
            }
            if let updated { try await confirm(updated, provider: provider) }
        }
    }

    @discardableResult
    func stop() async -> Bool {
        guard canRequestStop else {
            reportProblem("Another H3 action is in progress. Try Stop again when it finishes.", background: false)
            return false
        }
        stopRequested = true
        defer { stopRequested = false }
        await statusTask?.value
        let completed = await perform("Stopping H3 Lab…", isStop: true, reportBusy: true) { provider in
            guard var receipt else { return }
            if receipt.id != nil {
                receipt.stopAwaitingReadback = true
                try save(receipt, forStop: true)
            }
            let current: RentedPod? = if let id = receipt.id {
                try await provider.cockpitPod(id: id)
            } else {
                try await provider.cockpitPod(named: receipt.name)
            }
            guard let current else {
                if receipt.id == nil {
                    try clearMissingRental(named: receipt.name)
                } else {
                    forgetRemovedPod(receipt)
                }
                return
            }
            try await stop(current, provider: provider, reason: .user)
        }
        return completed && !mayBeBilling
    }

    func remove(approvedOutputs: Set<String> = [], podID: String? = nil) async {
        guard let receipt, receipt.stopped, let id = receipt.id, podID == nil || podID == id else { return }
        await perform("Removing the stopped pod…") { provider in
            if let current = try await provider.cockpitPod(id: id) {
                _ = try match(current)
                guard Self.retainsStoppedDisk(current) else {
                    try await confirm(current, provider: provider)
                    throw StudioError.message("The pod is running. Stop it before removing it.")
                }
                guard Set(uncollectedOutputs).isSubset(of: approvedOutputs), self.receipt?.id == id else {
                    throw StudioError.message("Review the outstanding outputs before removing this disk.")
                }
                try await provider.terminate(id: id)
                guard try await provider.cockpitPod(id: id) == nil else {
                    throw StudioError.message("RunPod has not confirmed removal. Check the pod again.")
                }
            }
            try save(nil)
        }
    }

    private func reconcile(_ provider: RunPodProvider, clearMissingRental: Bool) async throws {
        guard let receipt else { return }
        if let id = receipt.id {
            guard let current = try await provider.cockpitPod(id: id) else {
                forgetRemovedPod(receipt)
                return
            }
            try await confirm(current, provider: provider)
        } else if let current = try await provider.cockpitPod(named: receipt.name) {
            try await confirm(current, provider: provider)
        } else if clearMissingRental {
            try self.clearMissingRental(named: receipt.name)
        } else {
            throw StudioError.message("RunPod has no matching pod yet. Use Recover rental to clear the request.")
        }
    }

    /// A 404 under the rental's own key (`perform` checks it): gone, billing nothing, whatever awaited readback.
    private func forgetRemovedPod(_ receipt: Receipt) {
        try? save(nil)
        recoveryNotice = "RunPod has no pod \(receipt.id ?? receipt.name) any more. You can rent again."
    }

    private func clearMissingRental(named name: String) throws {
        try save(nil)
        recoveryNotice = "RunPod found no pod named \(name) using the rental’s key. You can rent again."
    }

    private func match(_ current: RentedPod) throws -> Receipt {
        guard let receipt, Self.validPodID(current.id),
              receipt.id == current.id || (receipt.id == nil && receipt.name == current.name) else {
            throw StudioError.message("RunPod returned a different pod. Check the rental in RunPod.")
        }
        return receipt
    }

    private func stop(_ current: RentedPod, provider: RunPodProvider, reason: TelemetryEndReason) async throws {
        traceStop(current, reason: reason)
        var matched = try match(current)
        if matched.id == nil {
            matched.id = current.id
            try save(matched, forStop: true)
        }
        readyURL = nil
        guard current.mayBeBilling || matched.resumeUnconfirmed == true else {
            guard current.status == "EXITED" || current.status == "TERMINATED" else {
                throw StudioError.message("RunPod reports " + current.status + ". Stop is unconfirmed.")
            }
            try await confirm(current, provider: provider, forStop: true)
            return
        }
        accountForRunningPod(current, receipt: &matched, at: clock())
        matched.stopAwaitingReadback = true
        try save(matched, forStop: true)
        do { try await provider.stop(id: current.id) } catch where Self.stopRefusedForStoppedPod(error) {
            // RunPod's 409 for a stopped pod (a resume it never started), then a stopped readback, confirms.
            guard let updated = try? await provider.cockpitPod(id: current.id), (try? match(updated)) != nil,
                  updated.status == "EXITED" || updated.status == "TERMINATED" else { throw error }
            matched.resumeUnconfirmed = nil
            try save(matched, forStop: true)
            try await confirm(updated, provider: provider, forStop: true, reason: reason)
            return
        }
        for attempt in 0 ..< 8 {
            guard let updated = try await provider.cockpitPod(id: current.id)
            else { throw StudioError.message("RunPod did not return the stopped pod.") }
            _ = try match(updated)
            if updated.status == "EXITED" || updated.status == "TERMINATED" {
                matched.resumeUnconfirmed = nil
                matched.accountForRunningTime(until: clock())
                try save(matched, forStop: true)
                try await confirm(updated, provider: provider, forStop: true, reason: reason)
                return
            }
            if attempt < 7 { try await Task.sleep(for: .seconds(2)) }
        }
        throw StudioError.message("RunPod has not confirmed the stop. Check the pod and retry if it is still running.")
    }

    @discardableResult
    private func perform(
        _ label: String, background: Bool = false, isStop: Bool = false, reportBusy: Bool = false,
        _ work: (RunPodProvider) async throws -> Void
    ) async -> Bool {
        guard action == nil, !stopRequested || isStop else {
            if reportBusy {
                reportProblem("Another H3 action is in progress. Try again when it finishes.", background: false)
            }
            return false
        }
        guard !unreadableReceipt else { return false }
        let key: String
        do {
            key = try credentials().trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            reportProblem("Could not read your RunPod key from Keychain. Check it in Settings.", background: background)
            return false
        }
        guard !key.isEmpty else {
            reportProblem("Add your RunPod key in Settings.", background: background)
            return false
        }
        guard receipt?.account == nil || receipt?.account == SavedPod.fingerprint(key) else {
            reportProblem("The H3 rental uses a different RunPod key. Restore it in Settings.", background: background)
            return false
        }
        action = label
        if !background || !keepProblemOnRefresh {
            problem = nil
            keepProblemOnRefresh = false
        }
        defer { action = nil }
        do {
            try await work(RunPodProvider(key: key, transport: transport))
            return true
        } catch is CancellationError {
            if isStop {
                reportProblem("Stopping H3 Lab was interrupted. Check the pod and try Stop again.", background: false)
            }
        } catch {
            if !background { StudioTelemetry.shared.record(.operationFailed(
                operation: .rental,
                error: TelemetryErrorKind(error)
            )) }
            let detail = error.localizedDescription
            reportProblem(isStop ? "RunPod did not confirm the stop. \(detail)" : detail, background: background)
        }
        return false
    }

    func reportProblem(_ text: String, background: Bool) {
        DevTrace.shared.event("H3 Lab problem", trace: receipt?.id, level: .warn, ["message": text])
        guard !background || !keepProblemOnRefresh else { return }
        problem = text
        keepProblemOnRefresh = !background
    }
}

extension CockpitPodRental {
    func currentProvider() throws -> RunPodProvider {
        let key = try credentials().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw StudioError.message("Add your RunPod key in Settings.") }
        return RunPodProvider(key: key, transport: transport)
    }

    func recordStopTime(_ stopAt: String?, of id: String) {
        if pod?.id == id { pod?.stopAt = stopAt }
    }

    func replaceInventory(_ updated: CockpitPodInventory?) {
        inventory = updated
    }

    func idleForSwap() async throws -> Bool {
        guard let endpoint, await queuedWork(endpoint) == false else {
            throw StudioError.message("Let the H3 queue finish and verify it is idle before switching.")
        }
        return true
    }

    func restore(_ saved: Receipt?) {
        receipt = saved
        receipt?.idleSince = nil
        if let policy = saved?.protection {
            spendingLimit = policy.spendingLimitUSD
            idleMinutes = policy.idleMinutes
            rentalProfile = policy.resolvedProfile
        }
    }

    func save(_ updated: Receipt?, forStop: Bool = false) throws {
        do {
            try compute?.store.update { $0.render = updated }
            if let updated, let id = updated.id, updated.stopped {
                try compute?.jobs.confirmStopped(podID: id, temporaryOutputs: updated.temporaryOutputs)
            }
        } catch where forStop && compute?.store.failure != nil {
            // Keep the stop intent and verified readback in memory. The store failure blocks new starts.
        }
        if let updated {
            if compute == nil { try preferences.set(JSONEncoder().encode(updated), forKey: Self.storageKey) }
        } else {
            if let endpoint {
                removedEndpoint = endpoint
                H3CockpitRun.removeSavedEndpoint(endpoint, from: preferences)
            }
            if compute == nil { preferences.removeObject(forKey: Self.storageKey) }
            lastGuardStatus = nil
            pod = nil
            readyURL = nil
        }
        receipt = updated
        if let compute { compute.refreshAwake() } else if monitor != nil { fallbackAwake.hold(mayBeBilling) }
    }
}

extension CockpitPodRental {
    static let guardStartupAllowance: TimeInterval = 15 * 60
    private func confirm(
        _ current: RentedPod, provider: RunPodProvider, forStop: Bool = false, reason: TelemetryEndReason? = nil
    ) async throws {
        guard try SavedPod.fingerprint(currentProvider().key) == SavedPod.fingerprint(provider.key) else {
            throw StudioError.message("Restore the RunPod account that owns this GPU.")
        }
        var receipt = try match(current)
        let previous = receipt
        receipt.lastProviderAt = clock()
        if receipt.resumeUnconfirmed == true {
            guard current.isRunning else {
                let elapsed = receipt.protection.map { max(0, clock().timeIntervalSince($0.startsAt)) } ?? 0
                if let policy = receipt.protection,
                   policy.minimumSpentUSD + elapsed * receipt.approvedRate / 3600 >= policy.spendingLimitUSD {
                    try await stop(current, provider: provider, reason: .budget)
                }
                return
            }
            receipt.resumeUnconfirmed = nil
        }
        if current.status == "TERMINATED" {
            try save(nil, forStop: forStop)
            previous.reportTransition(to: current, at: clock(), reason: reason)
            return
        }
        receipt.id = current.id
        receipt.stopped = compute == nil ? Self.retainsStoppedDisk(current) : !current.mayBeBilling
        if receipt.stopped { receipt.stopAwaitingReadback = nil }
        let now = clock()
        if current.isRunning {
            accountForRunningPod(current, receipt: &receipt, at: now)
        } else {
            receipt.idleSince = nil
        }
        try save(receipt, forStop: forStop)
        previous.reportTransition(to: current, at: now, reason: reason)
        pod = current
        if current.isRunning, compute?.store.records.replacementSpendFloor != nil {
            try compute?.store.update { $0.replacementSpendFloor = nil }
        }
        guard current.isRunning else { readyURL = nil; lastGuardStatus = nil; return }
        if current.cost > receipt.approvedRate {
            try await stop(current, provider: provider, reason: .error)
            throw StudioError.message("RunPod assigned a higher rate than approved. The pod was stopped.")
        }
        guard let policy = receipt.protection else { return }
        await keepStopTime(current, provider: provider, policy: policy, spent: receipt.observedSpendUSD ?? 0)
        try await checkRenderProtection(current, provider: provider, policy: policy, receipt: &receipt, now: now)
    }

    private func checkRenderProtection(
        _ current: RentedPod, provider: RunPodProvider, policy: CockpitPodProtection, receipt: inout Receipt, now: Date
    ) async throws {
        let title = policy.resolvedProfile.podTitle
        if receipt.observedSpendUSD ?? 0 >= effectiveSpendingLimit(for: current.id, policy: policy) {
            try await stop(current, provider: provider, reason: .budget)
            throw StudioError.message("\(title) reached its spending cap and was stopped.")
        }
        let url = provider.url(for: current, port: CockpitPodInventory.port)
        guard current.status == "RUNNING", await isReady(url, policy.resolvedProfile) else {
            readyURL = nil
            receipt.idleSince = nil
            try save(receipt)
            let lastVerified = lastGuardStatus
                .map { Date(timeIntervalSince1970: Double($0.observedAtMilliseconds) / 1000) }
                ?? policy.startsAt
            if receipt.guardInstalled == true, now.timeIntervalSince(lastVerified) >= Self.guardStartupAllowance {
                try await stop(current, provider: provider, reason: .error)
                throw StudioError
                    .message(
                        "\(title) did not confirm its protection within the startup grace period. The pod was stopped."
                    )
            }
            return
        }
        let idleSeconds: Double?
        if receipt.guardInstalled == true {
            let heartbeat = await tracePoll(current, policy: policy, heartbeat: guardStatus(url, policy), now: now)
            if let heartbeat, heartbeat.state == "preparing", heartbeat.podID == current.id,
               heartbeat.startsAtMilliseconds == policy.startsAtMilliseconds,
               now.timeIntervalSince(policy.startsAt) < Self.guardStartupAllowance {
                readyURL = nil
                lastGuardStatus = nil
                return
            }
            if heartbeat == nil, let lastGuardStatus, lastGuardStatus.podID == current.id,
               lastGuardStatus.startsAtMilliseconds == policy.startsAtMilliseconds,
               now.timeIntervalSince1970 - Double(lastGuardStatus.observedAtMilliseconds) / 1000 < 60 {
                // One interrupted health read must not kill a take with recently verified protection.
                readyURL = nil
                return
            }
            guard let heartbeat, heartbeat.isArmed(for: current.id, protection: policy, now: clock()) else {
                try await stop(current, provider: provider, reason: .error)
                throw StudioError
                    .message("\(title) could not confirm its spending and idle protection. The pod was stopped.")
            }
            lastGuardStatus = heartbeat
            receipt.lastAgentAt = Date(timeIntervalSince1970: Double(heartbeat.observedAtMilliseconds) / 1000)
            receipt.observedSpendUSD = max(receipt.observedSpendUSD ?? 0, heartbeat.spentUSD)
            idleSeconds = heartbeat.activity == "idle" ? heartbeat.watchdog?.idleSeconds : nil
        } else if let busy = await queuedWork(url) {
            receipt.idleSince = busy || !temporaryOutputsAtRisk.isEmpty ? nil : receipt.idleSince ?? now
            idleSeconds = receipt.idleSince.map { now.timeIntervalSince($0) }
        } else {
            receipt.idleSince = nil
            idleSeconds = nil
        }
        if policy.keepsRunningWhenIdle != true, let idleSeconds, idleSeconds >= Double(policy.idleMinutes * 60),
           temporaryOutputsAtRisk.isEmpty {
            try await stop(current, provider: provider, reason: .idle)
            throw StudioError.message("\(title) reached its idle limit and was stopped.")
        }
        try save(receipt)
        readyURL = url
        compute?.jobs.ready()
    }

    func startMonitoring() {
        guard monitor == nil else { return }
        if let compute { compute.refreshAwake() } else { fallbackAwake.hold(mayBeBilling) }
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                if self == nil { return }
                if self?.receipt != nil { await self?.refresh() }
                do {
                    try await Task.sleep(for: .seconds(self?.readyURL == nil ? 5 : 15))
                } catch { return }
            }
        }
    }

    func approveJob(id: UUID, stopAtUSD: Double) async throws {
        lastGuardStatus = try await acknowledgedJob(id: id, stopAtUSD: stopAtUSD)
    }
}
