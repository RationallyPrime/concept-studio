import Foundation

/// Image-specific fields preserve the original run receipts, cost floors and output custody.
enum ComputeLease: Codable {
    case training(SavedPod)
    case parked(SavedPod)
    case render(CockpitPodRental.Receipt)
    case discovered(RecoveredLease)

    var mayBill: Bool {
        switch self {
        case let .training(saved), let .parked(saved): saved.pod.mayBeBilling
        case let .render(receipt): !receipt.stopped
        case let .discovered(lease): lease.pod.mayBeBilling
        }
    }
}

/// Only migration and provider discovery can introduce additional billing IDs.
/// Stopped leases retain their image-specific receipts for collection and priced resume.
struct ComputeRecords: Codable {
    private(set) var active: ComputeLease?
    private(set) var retained = [ComputeLease]()
    private(set) var recovery = [ComputeLease]()

    private var leases: [ComputeLease] {
        [active].compactMap(\.self) + recovery + retained
    }

    var training: SavedPod? {
        get {
            for case let .training(saved) in leases {
                return saved
            }
            return nil
        }
        set {
            replace(newValue.map { [.training($0)] } ?? []) { if case .training = $0 { true } else { false } }
        }
    }

    var disks: [SavedPod] {
        get {
            leases.compactMap { if case let .parked(saved) = $0 { saved } else { nil } }
        }
        set {
            replace(newValue.map(ComputeLease.parked)) { if case .parked = $0 { true } else { false } }
        }
    }

    var render: CockpitPodRental.Receipt? {
        get {
            for case let .render(receipt) in leases {
                return receipt
            }
            return nil
        }
        set {
            replace(newValue.map { [.render($0)] } ?? []) { if case .render = $0 { true } else { false } }
        }
    }

    private mutating func replace(_ replacements: [ComputeLease], matching: (ComputeLease) -> Bool) {
        let updated = leases.filter { !matching($0) } + replacements
        let billing = updated.filter(\.mayBill)
        active = billing.first
        recovery = Array(billing.dropFirst())
        retained = updated.filter { !$0.mayBill }
    }

    var discovered: [RecoveredLease] {
        get { leases.compactMap { if case let .discovered(saved) = $0 { saved } else { nil } } }
        set { replace(newValue.map(ComputeLease.discovered)) { if case .discovered = $0 { true } else { false } } }
    }

    var pending: PendingTrainingRental?
    var replacementSpendFloor: Double?
    var awaitingStop: ComputeStop?
    var jobs = [ComputeJob]()
}

extension ComputeRecords {
    /// The GPU of each AI app's training job, or nil while RunPod has not confirmed that it rented one.
    var agentRentals: [UUID: SavedPod?] {
        var found: [UUID: SavedPod?] = [:]
        if let job = pending?.agentJob { found[job] = .some(nil) }
        for saved in [training].compactMap(\.self) + disks {
            if let job = saved.agentJob { found[job] = saved }
        }
        return found
    }
}

extension SavedPod {
    /// What a stopped GPU cost, or nil when Studio never saw it run.
    var agentCost: Double? {
        let cost = max(accruedGPUCostUSD, lastObservedGPUCostUSD ?? 0)
        return cost > 0 ? cost : nil
    }
}

struct RecoveredLease: Codable, Identifiable {
    let account: String
    var pod: RentedPod
    var id: String {
        account + "/" + pod.id
    }
}

struct ComputeStop: Codable, Equatable {
    let account: String
    let id: String
    let spent: Double
}

struct PendingTrainingRental: Codable {
    let account: String
    let name: String
    let started: Date
    let rate: Double
    let cap: Double
    let idleMinutes: Int
    let agentSecret: String
    let keepsRunningWhenIdle: Bool
    let rentsCaptionServer: Bool
    let hubTokenOnPod: Bool
    let templateID: String
    let trainer: String
    let volumeID: String?
    var agentJob: UUID?
}

@MainActor @Observable
final class ComputeStore {
    private(set) var records = ComputeRecords()
    private(set) var failure: String?
    let url: URL
    /// Told of an AI app's rental, and what it cost if that is known, before its record goes away.
    @ObservationIgnored var forgettingAgentRental: @MainActor (UUID, Double?) -> Void = { _, _ in }

    init(preferences: UserDefaults, url: URL) {
        self.url = url
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                records = try JSONDecoder().decode(ComputeRecords.self, from: Data(contentsOf: url))
            } else if [GPUWorkspace.activePodKey, GPUWorkspace.keptPodsKey, CockpitPodRental.storageKey]
                .contains(where: { preferences.object(forKey: $0) != nil }) {
                // A rental kept in the old preference keys is no longer read. It must not read as "no rental":
                // block starts and leave the keys untouched.
                throw StudioError.message(
                    "An earlier version of the app recorded a rental that this version does not read. "
                        + "Check RunPod for running pods and stop any that are not needed. "
                        + "New rentals stay blocked while that older record remains."
                )
            }
        } catch { failure = "Compute could not read or save the rental record. " + error.localizedDescription }
    }

    func update(_ change: (inout ComputeRecords) -> Void) throws {
        if let failure { throw StudioError.message(failure) }
        var next = records
        change(&next)
        let kept = Set(next.agentRentals.keys)
        for (job, rental) in records.agentRentals where !kept.contains(job) {
            // A request RunPod knows nothing of rented nothing.
            forgettingAgentRental(job, rental.map(\.agentCost) ?? 0)
        }
        do { try write(next) } catch {
            failure = "Compute could not save the rental record. " + error.localizedDescription
            throw error
        }
    }

    private func write(_ next: ComputeRecords) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(next).write(to: url, options: .atomic)
        records = next
    }

    /// Where the app keeps the rental record; the production composition root passes it in.
    static var defaultURL: URL {
        AdapterLibrary.defaultURL.deletingLastPathComponent().appendingPathComponent("compute.json")
    }
}
