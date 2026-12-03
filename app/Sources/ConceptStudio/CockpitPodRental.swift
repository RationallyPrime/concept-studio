import ConceptCore
import Foundation

struct CockpitRentalApproval {
    let offer: GPUOffer
    let spendingLimit: Double
    let idleMinutes: Int
}

/// The account and exact request name are recorded before create, including when its reply is lost.
/// An uncertain rental is recovered by name before the app can submit another billable request.
@MainActor @Observable
final class CockpitPodRental {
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
    }

    private static let storageKey = "ConceptStudio.cockpitPodRental"
    static func hasSavedRental(_ preferences: UserDefaults) -> Bool {
        preferences.data(forKey: storageKey) != nil
    }

    private let preferences: UserDefaults
    private let credentials: () throws -> String
    private let transport: any HTTPTransport
    var spendingLimit = GPUWorkspace.defaultRentalBudget
    var idleMinutes = GPUWorkspace.defaultIdleMinutes
    private(set) var lastGuardStatus: CockpitPodGuardStatus?
    @ObservationIgnored private let fallbackAwake = SleepAssertion.system()
    @ObservationIgnored private var monitor: Task<Void, Never>?
    private let clock: @Sendable () -> Date
    private let guardStatus: @Sendable (URL, CockpitPodProtection) async -> CockpitPodGuardStatus?
    private let queuedWork: @Sendable (URL) async -> Bool?
    private let isReady: @Sendable (URL) async -> Bool
    private(set) var receipt: Receipt?
    private(set) var pod: RentedPod?
    private(set) var inventory: CockpitPodInventory?
    private(set) var readyURL: URL?
    private(set) var removedEndpoint: URL?
    private(set) var action: String?
    private(set) var problem: String?
    @ObservationIgnored private var keepProblemOnRefresh = false
    private(set) var recoveryNotice: String?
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
        isReady: @escaping @Sendable (URL) async -> Bool = { url in
            guard let client = try? CockpitComfyClient(baseURL: url) else { return false }
            return await (try? client.isH3Ready()) == true
        }
    ) {
        self.preferences = preferences
        self.credentials = credentials
        self.transport = transport
        self.isReady = isReady
        self.clock = clock
        self.queuedWork = queuedWork
        self.guardStatus = guardStatus
        if let data = preferences.data(forKey: Self.storageKey) {
            do {
                receipt = try JSONDecoder().decode(Receipt.self, from: data)
                receipt?.idleSince = nil
                if let policy = receipt?.protection {
                    spendingLimit = policy.spendingLimitUSD
                    idleMinutes = policy.idleMinutes
                }
            } catch {
                unreadableReceipt = true
                problem = "The saved H3 rental could not be read. Check your pods in RunPod."
            }
        }
    }

    deinit { monitor?.cancel() }

    var mayBeBilling: Bool {
        unreadableReceipt || receipt?.stopped == false
    }

    var canRequestStop: Bool {
        !stopRequested && (action == nil || statusTask != nil)
    }

    var hourlyRate: Double? {
        pod.flatMap { $0.cost > 0 ? $0.cost : nil } ?? receipt?.approvedRate
    }

    var resumeOffer: GPUOffer? {
        inventory?.offers.first { $0.gpuID == receipt?.gpuID }
    }

    private var endpoint: URL? {
        guard let id = receipt?.id, Self.validPodID(id) else { return nil }
        return RunPodProvider.proxyURL(podID: id, port: CockpitPodInventory.port)
    }

    func waitsForPod(at server: String) -> Bool {
        guard let url = URL(string: server.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        return (endpoint == url && (readyURL == nil || stopRequested)) || removedEndpoint == url
    }

    var status: String {
        guard let receipt else { return "" }
        if receipt.id == nil { return "Waiting for RunPod to confirm the rental" }
        if pod?.status == "ERROR" { return "H3 Lab failed to start · Output storage retained" }
        if receipt.stopped { return "Stopped · Output storage retained" }
        if readyURL != nil { return "Running · H3 ready" }
        return pod?.status == "RUNNING" ? "Starting H3 Lab" : "Waiting for the cloud GPU"
    }

    func connectWhenReady(_ run: H3CockpitRun, retryAfter: Duration = .seconds(5)) async {
        guard let endpoint = readyURL?.absoluteString, let initialName = receipt?.name else { return }
        var priorSelection = run.server
        while !Task.isCancelled, readyURL?.absoluteString == endpoint, receipt?.name == initialName, !stopRequested,
              receipt?.connectOnReady == true || ((run.server.isEmpty || run.server == endpoint)
                  && run.connectedServer != endpoint) {
            if run.server != priorSelection, run.server != endpoint {
                if var pending = receipt, pending.connectOnReady {
                    pending.connectOnReady = false
                    do { try save(pending) } catch { problem = error.localizedDescription }
                }
                return
            }
            await connect(run)
            if run.server == endpoint { priorSelection = endpoint }
            if run.connectedServer == endpoint, receipt?.connectOnReady == false { return }
            do {
                try await Task.sleep(for: retryAfter)
            } catch { return }
        }
    }

    func connect(_ run: H3CockpitRun) async {
        guard !stopRequested, let address = readyURL?.absoluteString, let name = receipt?.name,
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

    func refreshOffers() async {
        await perform("Checking Secure Cloud GPUs…") { provider in
            inventory = nil
            inventory = try await provider.cockpitInventory()
        }
    }

    func rent(_ approval: CockpitRentalApproval) async {
        let quoted = approval.offer
        guard receipt == nil, !unreadableReceipt else { return }
        await perform("Renting H3 Lab…") { provider in
            recoveryNotice = nil
            let current = try await verifiedOffer(quoted, provider: provider)
            let name = "ConceptStudioCockpit-" + UUID().uuidString.lowercased()
            let policy = try approvedProtection(approval)
            guard let template = inventory?.template else { throw StudioError.message("Refresh the H3 GPU offers.") }
            try save(Receipt(
                name: name, account: SavedPod.fingerprint(provider.key), gpuID: current.gpuID,
                approvedRate: quoted.price, protection: policy, guardInstalled: true
            ))
            do {
                let rented = try await provider.createCockpitPod(
                    name: name, gpuID: current.gpuID, protection: policy, template: template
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

    func resume(_ approval: CockpitRentalApproval) async {
        let quoted = approval.offer
        guard let receipt, receipt.stopped, let id = receipt.id, receipt.gpuID == quoted.gpuID else { return }
        await perform("Starting H3 Lab…") { provider in
            guard let stopped = try await provider.cockpitPod(id: id) else { try save(nil); return }
            _ = try match(stopped)
            guard Self.retainsStoppedDisk(stopped) else { try await confirm(stopped, provider: provider); return }
            _ = try await verifiedOffer(quoted, provider: provider)
            let policy = try approvedProtection(approval)
            guard let template = inventory?.template else { throw StudioError.message("Refresh the H3 GPU offers.") }
            try await provider.prepareCockpitPodResume(id: id, protection: policy, template: template)
            var starting = receipt
            starting.protection = policy
            starting.guardInstalled = true
            starting.idleSince = nil
            lastGuardStatus = nil
            starting.stopped = false
            starting.approvedRate = quoted.price
            starting.connectOnReady = true
            try save(starting)
            pod = nil
            if let updated = try await provider.start(id: id) { try await confirm(updated, provider: provider) }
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
            guard let receipt else { return }
            let current: RentedPod? = if let id = receipt.id {
                try await provider.cockpitPod(id: id)
            } else {
                try await provider.cockpitPod(named: receipt.name)
            }
            guard let current else {
                if receipt.id == nil {
                    try clearMissingRental(named: receipt.name)
                } else {
                    try save(nil)
                }
                return
            }
            try await stop(current, provider: provider)
        }
        return completed && !mayBeBilling
    }

    func remove() async {
        guard let receipt, receipt.stopped, let id = receipt.id else { return }
        await perform("Removing the stopped pod…") { provider in
            if let current = try await provider.cockpitPod(id: id) {
                _ = try match(current)
                guard Self.retainsStoppedDisk(current) else {
                    try await confirm(current, provider: provider)
                    throw StudioError.message("The pod is running. Stop it before removing it.")
                }
                try await provider.terminate(id: id)
                guard try await provider.cockpitPod(id: id) == nil else {
                    throw StudioError.message("RunPod has not confirmed removal. Check the pod again.")
                }
            }
            try save(nil)
        }
    }

    private func verifiedOffer(_ quoted: GPUOffer, provider: RunPodProvider) async throws -> GPUOffer {
        let available = try await provider.cockpitInventory()
        inventory = available
        guard let current = available.offers.first(where: { $0.id == quoted.id }) else {
            throw StudioError.message("The selected GPU is no longer in stock. Choose another offer.")
        }
        guard current.price <= quoted.price else {
            throw StudioError.message("The hourly rate changed. Review the updated price before continuing.")
        }
        return current
    }

    private func reconcile(_ provider: RunPodProvider, clearMissingRental: Bool) async throws {
        guard let receipt else { return }
        if let id = receipt.id {
            guard let current = try await provider.cockpitPod(id: id) else { try save(nil); return }
            try await confirm(current, provider: provider)
        } else if let current = try await provider.cockpitPod(named: receipt.name) {
            try await confirm(current, provider: provider)
        } else if clearMissingRental {
            try self.clearMissingRental(named: receipt.name)
        } else {
            throw StudioError.message("RunPod has no matching pod yet. Use Recover rental to clear the request.")
        }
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

    private static func validPodID(_ id: String) -> Bool {
        id.range(of: #"^[a-zA-Z0-9]+$"#, options: .regularExpression) != nil
    }

    private static func retainsStoppedDisk(_ pod: RentedPod) -> Bool {
        pod.status == "EXITED" || pod.status == "ERROR"
    }

    private func stop(_ current: RentedPod, provider: RunPodProvider) async throws {
        var matched = try match(current)
        if matched.id == nil {
            matched.id = current.id
            try save(matched)
        }
        readyURL = nil
        if current.isRunning {
            accountForRunningPod(current, receipt: &matched, at: clock())
            try save(matched)
            try await provider.stop(id: current.id)
        }
        var last = current
        for _ in 0 ..< 8 {
            _ = try match(last)
            if !last.isRunning {
                if current.isRunning {
                    matched.accountForRunningTime(until: clock())
                    try save(matched)
                }
                try await confirm(last, provider: provider)
                return
            }
            guard let updated = try await provider.cockpitPod(id: current.id) else { try save(nil); return }
            last = updated
            if last.isRunning { try await Task.sleep(for: .seconds(2)) }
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
            let detail = error.localizedDescription
            reportProblem(isStop ? "RunPod did not confirm the stop. \(detail)" : detail, background: background)
        }
        return false
    }

    private func reportProblem(_ text: String, background: Bool) {
        guard !background || !keepProblemOnRefresh else { return }
        problem = text
        keepProblemOnRefresh = !background
    }

    private func save(_ updated: Receipt?) throws {
        if let updated {
            try preferences.set(JSONEncoder().encode(updated), forKey: Self.storageKey)
        } else {
            if let endpoint {
                removedEndpoint = endpoint
                H3CockpitRun.removeSavedEndpoint(endpoint, from: preferences)
            }
            preferences.removeObject(forKey: Self.storageKey)
            lastGuardStatus = nil
            pod = nil
            readyURL = nil
        }
        receipt = updated
        if monitor != nil { fallbackAwake.hold(mayBeBilling) }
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
    static let guardStartupAllowance: TimeInterval = 15 * 60
    private func accountForRunningPod(_ current: RentedPod, receipt: inout Receipt, at now: Date) {
        if receipt.protection == nil {
            let started = current.startedAt.flatMap {
                (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse($0))
                    ?? (try? Date.ISO8601FormatStyle().parse($0))
            }
            receipt.protection = CockpitPodProtection(
                spendingLimitUSD: spendingLimit, hourlyRateUSD: receipt.approvedRate, idleMinutes: idleMinutes,
                startsAt: min(started ?? now, now)
            )
        }
        receipt.accountForRunningTime(until: now)
    }

    private func confirm(_ current: RentedPod, provider: RunPodProvider) async throws {
        var receipt = try match(current)
        if current.status == "TERMINATED" { try save(nil); return }
        receipt.id = current.id
        receipt.stopped = Self.retainsStoppedDisk(current)
        let now = clock()
        if current.isRunning {
            accountForRunningPod(current, receipt: &receipt, at: now)
        } else {
            receipt.idleSince = nil
        }
        try save(receipt)
        pod = current
        guard current.isRunning else { readyURL = nil; lastGuardStatus = nil; return }
        if current.cost > receipt.approvedRate {
            try await stop(current, provider: provider)
            throw StudioError.message("RunPod assigned a higher rate than approved. The pod was stopped.")
        }
        guard let policy = receipt.protection else { return }
        if receipt.observedSpendUSD ?? 0 >= policy.spendingLimitUSD {
            try await stop(current, provider: provider)
            throw StudioError.message("H3 Lab reached its spending cap and was stopped.")
        }
        let url = provider.url(for: current, port: CockpitPodInventory.port)
        guard current.status == "RUNNING", await isReady(url) else {
            readyURL = nil
            receipt.idleSince = nil
            try save(receipt)
            let lastVerified = lastGuardStatus
                .map { Date(timeIntervalSince1970: Double($0.observedAtMilliseconds) / 1000) }
                ?? policy.startsAt
            if receipt.guardInstalled == true, now.timeIntervalSince(lastVerified) >= Self.guardStartupAllowance {
                try await stop(current, provider: provider)
                throw StudioError
                    .message(
                        "H3 Lab did not confirm its protection within the startup grace period. The pod was stopped."
                    )
            }
            return
        }
        if receipt.guardInstalled == true {
            let heartbeat = await guardStatus(url, policy)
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
                try await stop(current, provider: provider)
                throw StudioError
                    .message("H3 Lab could not confirm its spending and idle protection. The pod was stopped.")
            }
            lastGuardStatus = heartbeat
            receipt.observedSpendUSD = max(receipt.observedSpendUSD ?? 0, heartbeat.spentUSD)
        } else if let busy = await queuedWork(url) {
            receipt.idleSince = busy ? nil : receipt.idleSince ?? now
            if let idleSince = receipt.idleSince, now.timeIntervalSince(idleSince) >= Double(policy.idleMinutes * 60) {
                try await stop(current, provider: provider)
                throw StudioError.message("H3 Lab reached its idle limit and was stopped.")
            }
        } else {
            // Only consecutive successful empty-queue observations establish idle time.
            receipt.idleSince = nil
        }
        try save(receipt)
        readyURL = url
    }

    func startMonitoring() {
        guard monitor == nil else { return }
        fallbackAwake.hold(mayBeBilling)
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

    func quote(_ offer: GPUOffer) -> CockpitRentalApproval {
        CockpitRentalApproval(offer: offer, spendingLimit: spendingLimit, idleMinutes: idleMinutes)
    }

    private func approvedProtection(_ approval: CockpitRentalApproval) throws -> CockpitPodProtection {
        let rate = approval.offer.price
        let spendingLimit = approval.spendingLimit
        let idleMinutes = approval.idleMinutes
        let spent = receipt?.observedSpendUSD ?? 0
        guard spendingLimit.isFinite, spendingLimit > spent, rate.isFinite, rate > 0,
              (1 ... GPUWorkspace.maxWatchdogIdleMinutes).contains(idleMinutes) else {
            throw StudioError.message("Choose a spending cap above the amount already used and a valid idle interval.")
        }
        return CockpitPodProtection(
            spendingLimitUSD: spendingLimit,
            hourlyRateUSD: rate,
            idleMinutes: idleMinutes,
            startsAt: clock(),
            minimumSpentUSD: spent
        )
    }

    var protectionSummary: String {
        guard let receipt, let policy = receipt.protection else {
            return "This earlier rental needs ConceptStudio open for spending and idle protection."
        }
        let limits = "GPU cap " + StudioMoney.format(policy.spendingLimitUSD) + " · Idle stop after "
            + String(policy.idleMinutes) + " min."
        if let id = receipt.id, lastGuardStatus?.isArmed(for: id, protection: policy, now: clock()) == true {
            return limits + " The pod enforces both limits while the Mac is offline."
        }
        if receipt.guardInstalled == true {
            return limits + " Waiting for the pod to confirm protection. "
                + "If ConceptStudio quits now, GPU charges may continue."
        }
        return limits + " Keep ConceptStudio open and the Mac awake for this earlier rental. "
            + "Resuming from Cockpit installs offline protection."
    }
}
