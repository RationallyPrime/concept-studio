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
}

@MainActor @Observable
final class ComputeStore {
    private(set) var records = ComputeRecords()
    private(set) var failure: String?
    let url: URL

    init(preferences: UserDefaults, url: URL) {
        self.url = url
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                records = try JSONDecoder().decode(ComputeRecords.self, from: Data(contentsOf: url))
            } else {
                func legacyData(_ key: String) throws -> Data? {
                    guard let raw = preferences.object(forKey: key) else { return nil }
                    guard let data = raw as? Data else { throw StudioError.message("Unreadable saved rental: " + key) }
                    return data
                }
                let decoder = JSONDecoder()
                var adopted = ComputeRecords()
                if let data = try legacyData(GPUWorkspace.activePodKey) {
                    adopted.training = try decoder.decode(SavedPod.self, from: data)
                }
                if let data = try legacyData(GPUWorkspace.keptPodsKey) {
                    adopted.disks = try decoder.decode([SavedPod].self, from: data)
                    var seen = Set<String>()
                    if let active = adopted.training { seen.insert(active.runpodKey + "/" + active.pod.id) }
                    adopted.disks.removeAll { !seen.insert($0.runpodKey + "/" + $0.pod.id).inserted }
                }
                if let data = try legacyData(CockpitPodRental.storageKey) {
                    adopted.render = try decoder.decode(CockpitPodRental.Receipt.self, from: data)
                }
                if adopted.training != nil || adopted.render != nil || preferences
                    .object(forKey: GPUWorkspace.keptPodsKey) != nil {
                    try write(adopted)
                }
            }
            for key in [GPUWorkspace.activePodKey, GPUWorkspace.keptPodsKey, CockpitPodRental.storageKey] {
                preferences.removeObject(forKey: key)
            }
        } catch { failure = "Compute could not read or save the rental record. " + error.localizedDescription }
    }

    func update(_ change: (inout ComputeRecords) -> Void) throws {
        if let failure { throw StudioError.message(failure) }
        var next = records
        change(&next)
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

    static func location(preferences: UserDefaults) -> URL {
        if preferences === UserDefaults.standard {
            return AdapterLibrary.defaultURL.deletingLastPathComponent().appendingPathComponent("compute.json")
        }
        // Isolated defaults suites used by preview and test sessions own isolated stores as well.
        let key = "ConceptStudio.computeStoreID"
        let id = preferences.string(forKey: key).flatMap(UUID.init(uuidString:)) ?? UUID()
        preferences.set(id.uuidString, forKey: key)
        return FileManager.default.temporaryDirectory.appendingPathComponent(id.uuidString)
            .appendingPathComponent("compute.json")
    }
}
