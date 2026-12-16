import ConceptCore
import CryptoKit
import Foundation
import PrevisCore
import ShotsMedia

/// Offline matched held-out identity comparison for one retrieved LTX-2.5 training checkpoint.
/// Freezes matched clips through the normal `LTXClip.graph` path, blinds treatments behind
/// deterministic opaque codes until a human verdict is recorded, keeps automated similarity
/// scores separate from the human decision, and flags unknown training provenance or missing
/// arms as inconclusive without ever starting paid renders automatically.
struct LTXIdentityComparison: Codable, Equatable, Identifiable {
    enum Arm: String, Codable, CaseIterable, Equatable, Hashable {
        case off
        case on
        case noTrigger
        case noTriggerOff

        var label: String {
            switch self {
            case .off: "No adapter (baseline)"
            case .on: "Adapter on (learned)"
            case .noTrigger: "No-trigger bleed control"
            case .noTriggerOff: "No-trigger text baseline"
            }
        }

        var usesAdapter: Bool {
            self == .on || self == .noTrigger
        }

        var usesTrigger: Bool {
            self == .off || self == .on
        }

        static let requiredControls: [Self] = [.off, .on, .noTrigger]
    }

    struct HeldOutReference: Codable, Equatable, Identifiable {
        var id: String {
            sha256 + ":" + name
        }

        let name: String
        let relativePath: String
        let sha256: String
    }

    enum TrainingProvenance: Codable, Equatable {
        case verifiedLocal(inputDigest: String, trainingFileCount: Int)
        case unknown(reason: String)

        var isVerified: Bool {
            if case .verifiedLocal = self { return true }
            return false
        }
    }

    struct RecordedClip: Codable, Equatable {
        let relativePath: String
        let sha256: String
        let recordedAt: Date
    }

    struct PlannedClip: Codable, Equatable, Identifiable {
        let id: UUID
        let seed: Int
        let arm: Arm
        let presentationCode: String
        let displayIndex: Int
        let prompt: String
        let usesAdapter: Bool
        let usesTrigger: Bool
        let graphJSON: Data
        let graphDigest: String
        var recordedOutput: RecordedClip?

        func decodedGraph() throws -> JSONObject {
            guard let object = try JSONValue(parsing: graphJSON).objectValue else {
                throw StudioError.message("The frozen LTX comparison graph could not be read.")
            }
            return object
        }
    }

    struct BlindEntry: Equatable, Identifiable {
        var id: String {
            presentationCode
        }

        let presentationCode: String
        let seed: Int
        let displayIndex: Int
        let recordedOutput: RecordedClip?
    }

    struct BlindSeedGroup: Equatable, Identifiable {
        var id: Int {
            seed
        }

        let seed: Int
        let entries: [BlindEntry]
    }

    struct BlindSheet: Equatable {
        let comparisonID: UUID
        let planDigest: String
        let groups: [BlindSeedGroup]
    }

    enum SeedChoice: Codable, Equatable {
        case preferred(code: String)
        case tie
        case noneAcceptable
    }

    enum OverallDecision: String, Codable, CaseIterable, Equatable {
        case adoptForCast = "Adopt for Cast & World"
        case keepTraining = "Continue training"
        case reject = "Reject checkpoint"
        case inconclusive = "Inconclusive"
    }

    /// Authoritative human blind decision; never populated or overridden by automated metrics.
    struct HumanVerdict: Codable, Equatable {
        var seedChoices: [Int: SeedChoice]
        var bleedObservedCodes: [String]
        var decision: OverallDecision
        var notes: String
        var recordedAt: Date

        init(
            seedChoices: [Int: SeedChoice],
            bleedObservedCodes: [String] = [],
            decision: OverallDecision,
            notes: String = "",
            recordedAt: Date = Date()
        ) {
            self.seedChoices = seedChoices
            self.bleedObservedCodes = bleedObservedCodes
            self.decision = decision
            self.notes = notes
            self.recordedAt = recordedAt
        }
    }

    /// Advisory automated likeness metric kept strictly separate from `HumanVerdict`.
    struct AutomatedScore: Codable, Equatable, Identifiable {
        var id: String {
            presentationCode + ":" + metricName
        }

        let presentationCode: String
        let metricName: String
        let score: Double
        let ceilingScore: Double?
        let measuredAt: Date
    }

    struct RevealedClip: Equatable, Identifiable {
        var id: String {
            presentationCode
        }

        let presentationCode: String
        let seed: Int
        let arm: Arm
        let prompt: String
        let usesAdapter: Bool
        let usesTrigger: Bool
        let checkpointPath: String
        let checkpointDigest: String
        let recordedOutput: RecordedClip?
    }

    enum EvidenceStatus: Equatable {
        case complete
        case inconclusive(reasons: [String])

        var isComplete: Bool {
            if case .complete = self { return true }
            return false
        }

        var reasons: [String] {
            switch self {
            case .complete: []
            case let .inconclusive(reasons): reasons
            }
        }
    }

    struct PlanSpec {
        var run: TrainingRun
        var checkpointPath: String
        var trigger: String
        var promptWithTrigger: String
        var promptWithoutTrigger: String
        var seeds: [Int] = LTXIdentityComparison.defaultSeeds
        var frames: Int = LTXIdentityComparison.defaultFrames
        var canvas: ShotCanvas = LTXIdentityComparison.defaultCanvas
        var adapterStrength: Double = 1.0
        var includeNeutralBaseline = false
        var heldOutFiles: [URL]
        var projectFolder: URL
        var knownTrainingDigests: Set<String>?
        var verifiedTrainingInputDigest: String?
        var blindShuffleSeed: UInt64 = 1
    }

    static let currentVersion = 1
    static let defaultSeeds = [42, 117, 831]
    static let defaultFrames = 121
    static let defaultCanvas = ShotCanvas(width: 768, height: 512)
    static let folderName = "ltx-identity-comparisons"

    var version = LTXIdentityComparison.currentVersion
    let id: UUID
    let createdAt: Date
    let runID: String
    let checkpointPath: String
    let checkpointDigest: String
    let trigger: String
    let promptWithTrigger: String
    let promptWithoutTrigger: String
    let seeds: [Int]
    let frames: Int
    let canvas: ShotCanvas
    let adapterStrength: Double
    let arms: [Arm]
    let heldOutReferences: [HeldOutReference]
    let trainingProvenance: TrainingProvenance
    let blindShuffleSeed: UInt64
    let planDigest: String
    var clips: [PlannedClip]
    var humanVerdict: HumanVerdict?
    var automatedScores: [AutomatedScore] = []

    /// Exact number of billable LTX clip renders required for this matched comparison.
    var billableClipCount: Int {
        clips.count
    }

    var billableSummary: String {
        let armList = arms.map(\.label).joined(separator: ", ")
        return "\(billableClipCount) billable clips (\(seeds.count) seeds × \(arms.count) controls: \(armList)). "
            + "No paid render starts automatically."
    }

    var hasCompleteControlGroup: Bool {
        let required = Set(Arm.requiredControls)
        let presentArms = Set(arms)
        guard required.isSubset(of: presentArms) else { return false }
        return seeds.allSatisfy { seed in
            let seedArms = Set(clips.filter { $0.seed == seed }.map(\.arm))
            return required.isSubset(of: seedArms)
        }
    }

    var hasDistinctPresentationCodes: Bool {
        let codes = clips.map(\.presentationCode)
        return codes.count == Set(codes).count && codes.allSatisfy { !$0.isEmpty }
    }

    /// Blind presentation sheet: hides arm, adapter, trigger, and prompt until human selection.
    func blindSheet() -> BlindSheet {
        let groups = seeds.map { seed in
            let entries = clips
                .filter { $0.seed == seed }
                .sorted { $0.displayIndex < $1.displayIndex }
                .map {
                    BlindEntry(
                        presentationCode: $0.presentationCode,
                        seed: $0.seed,
                        displayIndex: $0.displayIndex,
                        recordedOutput: $0.recordedOutput
                    )
                }
            return BlindSeedGroup(seed: seed, entries: entries)
        }
        return BlindSheet(comparisonID: id, planDigest: planDigest, groups: groups)
    }

    mutating func recordOutput(forCode code: String, fileURL: URL, in projectFolder: URL) throws {
        guard let index = clips.firstIndex(where: { $0.presentationCode == code }) else {
            throw StudioError.message("Unknown blind presentation code “\(code)”.")
        }
        let relative = try ComputeJobRequest.relative(fileURL, within: projectFolder)
        guard let confined = ReferenceAssetPaths.confinedURL(
            relativePath: relative, in: projectFolder, requireExisting: true
        ) else {
            throw StudioError.message("Recorded clip “\(relative)” must reside inside the project folder.")
        }
        let digest = try RunArtifacts.sha256(of: confined)
        clips[index].recordedOutput = RecordedClip(relativePath: relative, sha256: digest, recordedAt: Date())
    }

    mutating func recordHumanVerdict(_ verdict: HumanVerdict) throws {
        let validCodes = Set(clips.map(\.presentationCode))
        for (seed, choice) in verdict.seedChoices {
            guard seeds.contains(seed) else {
                throw StudioError.message("Verdict references seed \(seed), which is not part of this comparison.")
            }
            if case let .preferred(code) = choice {
                let seedCodes = Set(clips.filter { $0.seed == seed }.map(\.presentationCode))
                guard seedCodes.contains(code) else {
                    throw StudioError.message("Choice “\(code)” does not belong to seed \(seed).")
                }
            }
        }
        for code in verdict.bleedObservedCodes where !validCodes.contains(code) {
            throw StudioError.message("Bleed note references unknown code “\(code)”.")
        }
        let completedSeeds = seeds.filter { seed in
            Arm.requiredControls.allSatisfy { arm in
                clips.first(where: { $0.seed == seed && $0.arm == arm })?.recordedOutput != nil
            }
        }
        if verdict.decision != .inconclusive {
            let missing = completedSeeds.filter { verdict.seedChoices[$0] == nil }
            guard missing.isEmpty else {
                throw StudioError.message(
                    "Record a blind choice for every completed seed before saving this verdict."
                )
            }
            if completedSeeds.isEmpty, verdict.seedChoices.isEmpty {
                throw StudioError.message("Select at least one blind choice or mark the comparison inconclusive.")
            }
        }
        humanVerdict = verdict
    }

    /// Stores advisory automated metrics without setting, changing, or unlocking the human verdict.
    mutating func recordAutomatedScore(_ score: AutomatedScore) throws {
        guard clips.contains(where: { $0.presentationCode == score.presentationCode }) else {
            throw StudioError.message("Automated score references unknown code “\(score.presentationCode)”.")
        }
        guard score.score.isFinite else {
            throw StudioError.message("Automated similarity score must be finite.")
        }
        automatedScores.removeAll { $0.id == score.id }
        automatedScores.append(score)
    }

    /// Repeatable blind reveal, refused until a human verdict has been recorded.
    func reveal() throws -> [RevealedClip] {
        guard humanVerdict != nil else {
            throw StudioError.message("Record your blind human verdict before revealing treatments.")
        }
        return clips
            .sorted { ($0.seed, $0.displayIndex, $0.presentationCode) < ($1.seed, $1.displayIndex, $1.presentationCode)
            }
            .map {
                RevealedClip(
                    presentationCode: $0.presentationCode,
                    seed: $0.seed,
                    arm: $0.arm,
                    prompt: $0.prompt,
                    usesAdapter: $0.usesAdapter,
                    usesTrigger: $0.usesTrigger,
                    checkpointPath: checkpointPath,
                    checkpointDigest: checkpointDigest,
                    recordedOutput: $0.recordedOutput
                )
            }
    }

    func evidenceStatus(in projectFolder: URL) -> EvidenceStatus {
        var reasons: [String] = []
        if case let .unknown(reason) = trainingProvenance {
            reasons.append(reason)
        }
        if !hasCompleteControlGroup {
            reasons.append("The control group is incomplete (off, on, and no-trigger arms are required).")
        }
        for seed in seeds {
            for arm in Arm.requiredControls {
                guard let clip = clips.first(where: { $0.seed == seed && $0.arm == arm }) else {
                    reasons.append("Missing \(arm.label) clip for seed \(seed).")
                    continue
                }
                guard let recorded = clip.recordedOutput else {
                    reasons.append("Missing recorded output for \(arm.label) on seed \(seed).")
                    continue
                }
                guard let url = ReferenceAssetPaths.confinedURL(
                          relativePath: recorded.relativePath, in: projectFolder, requireExisting: true
                      ),
                      (try? RunArtifacts.sha256(of: url)) == recorded.sha256
                else {
                    reasons.append("Recorded output for \(arm.label) on seed \(seed) is missing or changed on disk.")
                    continue
                }
            }
        }
        return reasons.isEmpty ? .complete : .inconclusive(reasons: reasons)
    }
}
