import ConceptCore
import Foundation

struct CockpitPodInventory {
    static let templateID = "9c1fsdxfq5"
    static let minimumCUDA = "13.0"
    static let port = 8188
    static let compactGPU = "NVIDIA GeForce RTX 5090"

    static func profile(for gpuID: String) -> String? {
        switch gpuID {
        case compactGPU: "32 GB · RTX 5090"
        case "NVIDIA RTX PRO 6000 Blackwell Server Edition", "NVIDIA RTX PRO 6000 Blackwell Workstation Edition":
            "96 GB · RTX PRO 6000"
        default: nil
        }
    }

    struct Template: Decodable {
        let name: String
        let ports: [String]
        let disk: Int
        let mounts: Mounts?
        let entrypoint: [String]?
        let cmd: [String]?
        let env: [String: String]?

        var protectedBootCommand: String? {
            guard entrypoint == ["/bin/bash", "-lc"], let cmd, cmd.count == 1,
                  cmd[0].contains("RationallyPrime/h3-pod-kit/resolve/main/kit/boot/boot-v2.sh"),
                  env?["RUNPOD_API_KEY"] == nil else { return nil }
            return cmd[0]
        }
    }

    struct Mounts: Decodable {
        let persistent: PersistentDisk?
    }

    struct PersistentDisk: Decodable {
        let size: Int
        let path: String
    }

    let template: Template
    let offers: [GPUOffer]
}

struct CockpitPodRejection: LocalizedError {
    let status: Int

    var errorDescription: String? {
        switch status {
        case 401, 403: "RunPod could not accept your key. Check it in Settings."
        case 402: "RunPod reports insufficient account balance. Add funds in RunPod."
        case 404: "The H3 Lab template is unavailable to this RunPod account."
        case 409, 429: "This GPU is no longer available. Refresh the GPU list."
        default: "RunPod declined the H3 rental (HTTP \(status)). Refresh the offers and try again."
        }
    }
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
    }

    private static let storageKey = "ConceptStudio.cockpitPodRental"
    static func hasSavedRental(_ preferences: UserDefaults) -> Bool {
        preferences.data(forKey: storageKey) != nil
    }

    private let preferences: UserDefaults
    private let credentials: () throws -> String
    private let transport: any HTTPTransport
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
        isReady: @escaping @Sendable (URL) async -> Bool = { url in
            guard let client = try? CockpitComfyClient(baseURL: url) else { return false }
            return await (try? client.isH3Ready()) == true
        }
    ) {
        self.preferences = preferences
        self.credentials = credentials
        self.transport = transport
        self.isReady = isReady
        if let data = preferences.data(forKey: Self.storageKey) {
            do {
                receipt = try JSONDecoder().decode(Receipt.self, from: data)
            } catch {
                unreadableReceipt = true
                problem = "The saved H3 rental could not be read. Check your pods in RunPod."
            }
        }
    }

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

    func rent(_ quoted: GPUOffer) async {
        guard receipt == nil, !unreadableReceipt else { return }
        await perform("Renting H3 Lab…") { provider in
            recoveryNotice = nil
            let current = try await verifiedOffer(quoted, provider: provider)
            let name = "ConceptStudioCockpit-" + UUID().uuidString.lowercased()
            try save(Receipt(
                name: name, account: SavedPod.fingerprint(provider.key), gpuID: current.gpuID,
                approvedRate: quoted.price
            ))
            do {
                let rented = try await provider.createCockpitPod(name: name, gpuID: current.gpuID)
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

    func resume(_ quoted: GPUOffer) async {
        guard let receipt, receipt.stopped, let id = receipt.id, receipt.gpuID == quoted.gpuID else { return }
        await perform("Starting H3 Lab…") { provider in
            guard let stopped = try await provider.cockpitPod(id: id) else { try save(nil); return }
            _ = try match(stopped)
            guard Self.retainsStoppedDisk(stopped) else { try await confirm(stopped, provider: provider); return }
            _ = try await verifiedOffer(quoted, provider: provider)
            var starting = receipt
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

    private func confirm(_ current: RentedPod, provider: RunPodProvider) async throws {
        var receipt = try match(current)
        if current.status == "TERMINATED" { try save(nil); return }
        receipt.id = current.id
        receipt.stopped = Self.retainsStoppedDisk(current)
        try save(receipt)
        pod = current
        if current.isRunning, current.cost > receipt.approvedRate {
            try await stop(current, provider: provider)
            throw StudioError.message("RunPod assigned a higher rate than approved. The pod was stopped.")
        }
        guard current.status == "RUNNING" else { readyURL = nil; return }
        let url = provider.url(for: current, port: CockpitPodInventory.port)
        readyURL = await isReady(url) ? url : nil
    }

    private func stop(_ current: RentedPod, provider: RunPodProvider) async throws {
        var matched = try match(current)
        if matched.id == nil {
            matched.id = current.id
            try save(matched)
        }
        readyURL = nil
        if current.isRunning { try await provider.stop(id: current.id) }
        var last = current
        for _ in 0 ..< 8 {
            _ = try match(last)
            if !last.isRunning {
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
            pod = nil
            readyURL = nil
        }
        receipt = updated
    }
}

@MainActor
extension StudioSession {
    func restoreCockpitRental() {
        guard !demoMode, cockpitPodRental == nil,
              CockpitPodRental.hasSavedRental(preferences) else { return }
        let rental = h3Rental()
        Task { await rental.refresh() }
    }

    func h3Rental() -> CockpitPodRental {
        if let cockpitPodRental { return cockpitPodRental }
        let rental = CockpitPodRental(preferences: preferences, credentials: { [weak self] in
            try self?.keyStore.read("runpod") ?? ""
        }, transport: gpu.transport)
        cockpitPodRental = rental
        return rental
    }
}
