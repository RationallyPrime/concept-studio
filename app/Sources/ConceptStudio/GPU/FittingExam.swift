import ConceptCore
import CryptoKit
import Foundation
import ImageIO
import PrevisCore
import ShotsMedia

/// Studio-side blind exam for one saved pruned Ref2VA fitting adapter (`KRA-1594 · F51`).
/// Connects `pod/scripts/fitting_exam.py` (`plan`, `blind`, `tally`) to Studio's real H3 Ref2VA
/// Cockpit render graph, constrains roles to `FittingDataset` (`outfit`/`item`), requires verified
/// training evidence and seen-identity/outfit guards beyond image hashes before marking anything
/// held-out, keeps target photographs strictly for human judging, rejects identical pair outputs as
/// inconclusive, and invalidates decisions if outputs are replaced.
struct FittingExam: Codable, Equatable, Identifiable, Sendable {
    /// Constrained to the real roles `FittingDataset` trains (`outfit` and `item` -> `object`).
    enum Kind: String, Codable, CaseIterable, Equatable, Sendable {
        case outfit
        case object

        init?(trainingRole: ReferenceAssetRole) {
            switch trainingRole {
            case .outfit: self = .outfit
            case .item: self = .object
            default: return nil
            }
        }

        var displayName: String {
            switch self {
            case .outfit: "Outfit change"
            case .object: "Prop action"
            }
        }

        var referenceOrder: [String] {
            switch self {
            case .outfit: ["customer", "outfit on the wearer"]
            case .object: ["customer", "object"]
            }
        }

        var secondaryRole: ReferenceAssetRole {
            switch self {
            case .outfit: .outfit
            case .object: .item
            }
        }
    }

    enum Check: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
        case shoulders
        case limbs
        case identity
        case motion

        var label: String {
            switch self {
            case .shoulders: "Shoulders"
            case .limbs: "Limbs"
            case .identity: "Identity"
            case .motion: "Motion"
            }
        }
    }

    enum Arm: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
        case off
        case on

        var label: String {
            switch self {
            case .off: "Adapter off (base Ref2VA)"
            case .on: "Adapter on (pruned Ref2VA fitting)"
            }
        }
    }

    struct TrainingEvidence: Codable, Equatable, Sendable {
        let inputDigest: String
        let trainingRole: ReferenceAssetRole
        let trainingPairCount: Int
        let trainingImageDigests: Set<String>
        let seenPeople: Set<String>
        let seenThings: Set<String>
        let seenAssetIDs: Set<UUID>
    }

    struct RetainedMedia: Codable, Equatable, Sendable {
        let name: String
        let relativePath: String
        let sha256: String
    }

    struct RecordedOutput: Codable, Equatable, Sendable {
        let relativePath: String
        let sha256: String
        let recordedAt: Date
    }

    /// Frozen H3 Ref2VA render contract for one control take.
    /// Carries the real ComfyUI Cockpit graph (`ShotPlan.referenceCheckpoint` + `picture_1`/`picture_2`
    /// in training order + node `155` LoRA off/on) and never binds the human-judging target.
    struct Ref2VARequest: Codable, Equatable, Sendable {
        let checkpointModel: String
        let partition: String
        let seed: Int
        let frames: Int
        let adapterPath: String?
        let adapterDigest: String?
        let adapterStrength: Double?
        let referenceSections: String
        let prompt: String
        let orderedRoles: [String]
        let orderedReferencePaths: [String]
        let targetExcludedFromModel: Bool
        let graphJSON: Data

        func decodedGraph() throws -> JSONObject {
            guard let object = try JSONValue(parsing: graphJSON).objectValue else {
                throw StudioError.message("The frozen Ref2VA exam graph could not be read.")
            }
            return object
        }
    }

    /// Keep the acknowledged ticket and charge after the pending fields are cleared.
    struct ServerlessReceipt: Codable, Equatable, Sendable {
        let computeID: UUID
        let endpoint: RunPodServerless.Endpoint
        let attempt: UUID
        var remoteID: String?
        var executionMS: Int?
    }

    struct PlannedTake: Codable, Equatable, Identifiable, Sendable {
        let id: String
        let transferID: String
        let seed: Int
        let arm: Arm
        let blindCode: String
        let ref2vaRequest: Ref2VARequest
        var clientID: UUID?
        var promptID: String?
        var submittedAt: Date?
        var recordedOutput: RecordedOutput?
        var serverless: ServerlessReceipt?

        var hasPendingSubmission: Bool {
            clientID != nil || submittedAt != nil || promptID != nil
        }
    }

    struct Transfer: Codable, Equatable, Identifiable, Sendable {
        let id: String
        let customer: String
        let wearer: String?
        let thing: String
        let pose: String
        let isHeldOut: Bool
        let personReference: RetainedMedia
        let secondaryReference: RetainedMedia
        /// Photograph of the real dressed person for human judging only; never bound into Ref2VA inputs.
        let judgingTarget: RetainedMedia?
        let prompt: String
        var takes: [PlannedTake]
    }

    struct BlindPair: Codable, Equatable, Identifiable, Sendable {
        var id: Int {
            pair
        }

        let pair: Int
        let left: String
        let right: String
        /// Optional project-relative path to the real dressed target photo for human judging only.
        let judgingTargetPath: String?
    }

    struct BlindSheet: Codable, Equatable, Sendable {
        let version: Int
        let examID: UUID
        let examDigest: String
        let checks: [Check]
        let pairs: [BlindPair]
    }

    struct PairChoice: Codable, Equatable, Sendable {
        let left: String
        let right: String
        /// `nil` represents an explicit "neither take" answer (matching `fitting_exam.py`).
        let chosen: String?
    }

    struct TakeAssessment: Codable, Equatable, Sendable {
        let code: String
        let rejectedReason: String?
        let hasTarget: Bool
        let checks: [Check: Bool]
    }

    struct CaseSpec: Sendable {
        var customer: String
        var wearer: String?
        var thing: String
        var pose: String
        var isHeldOut: Bool
        var personPhoto: URL
        var referencePhoto: URL
        var targetPhoto: URL?
        var prompt: String
        var personAssetID: UUID?
        var referenceAssetID: UUID?
    }

    struct PlanSpec: Sendable {
        var run: TrainingRun
        var checkpointPath: String
        var kind: Kind
        var seeds: [Int] = [42, 117]
        var frames: Int = 5
        var adapterStrength: Double = 1.0
        var cases: [CaseSpec]
        var projectFolder: URL
        var trainingEvidence: TrainingEvidence?
        var extraSeenPeople: [String] = []
        var extraSeenThings: [String] = []
        var productionAssets: [ProductionAsset] = []
        var productionDirectory: URL?
        var blindSeed: UInt64 = 1
        var hourlyRateUSD: Double?
        var estimatedSecondsPerTake: Double?
    }

    static let currentVersion = 2
    static let folderName = "fitting-exams"
    static let defaultFrameChoices = [5, 22, 39, 56, 73]
    static let limitsNotice =
        "Blind preference and listed checks only. Nothing here measures whether a garment "
            + "would fit a person, and stills cannot judge motion."
    static let routeLimitsNotice =
        "RunPod Serverless renders the matched takes with the same two pictures, prompt and seed. "
            + "The judging photo stays on this Mac."

    var version = FittingExam.currentVersion
    let id: UUID
    let createdAt: Date
    let runID: String
    let checkpointPath: String
    let checkpointDigest: String
    let kind: Kind
    let referenceOrder: [String]
    let seeds: [Int]
    let frames: Int
    let adapterStrength: Double
    let blindSeed: UInt64
    let examDigest: String
    let estimatedTotalUSD: Double?
    let trainingEvidence: TrainingEvidence?
    var transfers: [Transfer]
    var blindPairs: [BlindPair]
    var pairChoices: [PairChoice] = []
    var assessments: [TakeAssessment] = []
    var revealedAt: Date?

    var billableTakeCount: Int {
        transfers.reduce(0) { $0 + $1.takes.count }
    }

    var billableSummary: String {
        let base = "\(billableTakeCount) billable Ref2VA control takes "
            + "(\(transfers.count) transfer(s) × \(seeds.count) seed(s) × 2 arms: off and on)."
        let cost = estimatedTotalUSD.map { " Estimated total: \(StudioMoney.format($0))." } ?? ""
        return base + cost + " Review each pair’s price and private transfers before sending."
    }

    func blindSheet() -> BlindSheet {
        BlindSheet(
            version: Self.currentVersion,
            examID: id,
            examDigest: examDigest,
            checks: Check.allCases,
            pairs: blindPairs
        )
    }

    func storageDirectory(in projectFolder: URL) throws -> URL {
        let relative = "results/\(Self.folderName)/\(id.uuidString)"
        guard let dir = ReferenceAssetPaths.confinedURL(
            relativePath: relative, in: projectFolder, requireExisting: false
        ) else {
            throw StudioError.message("Invalid fitting exam storage path.")
        }
        return dir
    }

    func save(in projectFolder: URL) throws {
        let dir = try storageDirectory(in: projectFolder)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        try AtomicFile.write(encoder.encode(self), to: dir.appendingPathComponent("exam-state.json"))
    }

    static func load(from fileURL: URL) throws -> Self {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try decoder.decode(Self.self, from: Data(contentsOf: fileURL))
    }

    static func loadAll(in projectFolder: URL) throws -> [Self] {
        guard let root = ReferenceAssetPaths.confinedURL(
            relativePath: "results/\(folderName)", in: projectFolder, requireExisting: true
        ) else { return [] }
        let entries = try FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        )
        var loaded: [Self] = []
        for folder in entries {
            let file = folder.appendingPathComponent("exam-state.json")
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
            try loaded.append(load(from: file))
        }
        return loaded.sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
    }

    static func normalizedIdentity(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .lowercased()
    }
}
