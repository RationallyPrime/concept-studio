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
        var frameCount: Int?
        var width: Int?
        var height: Int?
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
    var revealedAt: Date?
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
}

extension LTXIdentityComparison {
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

    mutating func recordOutput(
        forCode code: String, fileURL: URL, in projectFolder: URL, recordedAt: Date = Date()
    ) async throws {
        guard revealedAt == nil else {
            throw StudioError.message("Clips cannot be changed after treatments have been revealed.")
        }
        guard let index = clips.firstIndex(where: { $0.presentationCode == code }) else {
            throw StudioError.message("Unknown blind presentation code “\(code)”.")
        }
        let relative = try ComputeJobRequest.relative(fileURL, within: projectFolder)
        guard let confined = ReferenceAssetPaths.confinedURL(
            relativePath: relative, in: projectFolder, requireExisting: true
        ) else {
            throw StudioError.message("Recorded clip must reside inside the project folder.")
        }
        let media = try await verifyReadableVideo(at: confined)
        let digest = try RunArtifacts.sha256(of: confined)
        let wholeSecond = Date(timeIntervalSince1970: recordedAt.timeIntervalSince1970.rounded(.towardZero))
        clips[index].recordedOutput = RecordedClip(
            relativePath: relative, sha256: digest, recordedAt: wholeSecond,
            frameCount: media.frameCount, width: media.width, height: media.height
        )
        // Updating evidence before reveal clears any prior draft verdict so the reviewer decides on the current set.
        humanVerdict = nil
    }

    /// Copies a rendered clip under the opaque presentation code so source filenames cannot disclose treatments.
    mutating func importOutput(
        forCode code: String, from sourceURL: URL, in projectFolder: URL, recordedAt: Date = Date()
    ) async throws {
        guard revealedAt == nil else {
            throw StudioError.message("Clips cannot be changed after treatments have been revealed.")
        }
        guard let existingIndex = clips.firstIndex(where: { $0.presentationCode == code }) else {
            throw StudioError.message("Unknown blind presentation code “\(code)”.")
        }
        let resolvedSource = sourceURL.resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: resolvedSource.path) else {
            throw StudioError.message("The selected clip file could not be found.")
        }
        // Validate readable video BEFORE touching disk so failed imports never invalidate an existing saved clip.
        _ = try await verifyReadableVideo(at: resolvedSource)
        let previousPath = clips[existingIndex].recordedOutput?.relativePath
        let clipsFolder = try storageDirectory(in: projectFolder).appendingPathComponent("clips", isDirectory: true)
        try FileManager.default.createDirectory(at: clipsFolder, withIntermediateDirectories: true)
        let rawExt = resolvedSource.pathExtension.lowercased()
        let ext = rawExt.isEmpty || !rawExt.allSatisfy(\.isASCII) ? "mp4" : rawExt
        let destination = clipsFolder.appendingPathComponent("\(code).\(ext)")
        let data = try Data(contentsOf: resolvedSource)
        try AtomicFile.write(data, to: destination)
        try await recordOutput(forCode: code, fileURL: destination, in: projectFolder, recordedAt: recordedAt)
        if let previousPath,
           previousPath != clips[existingIndex].recordedOutput?.relativePath,
           let oldURL = ReferenceAssetPaths.confinedURL(
               relativePath: previousPath, in: projectFolder, requireExisting: true
           ),
           oldURL.deletingLastPathComponent().standardizedFileURL == clipsFolder.standardizedFileURL {
            try? FileManager.default.removeItem(at: oldURL)
        }
    }

    private func verifyReadableVideo(at url: URL) async throws -> TakeMedia {
        do {
            let media = try await TakeMedia.measure(url)
            guard media.frameCount > 0, media.width > 0, media.height > 0 else {
                throw StudioError.message("Attached file must contain a readable video track.")
            }
            return media
        } catch let error as StudioError {
            throw error
        } catch {
            throw StudioError.message("Attached file must contain a readable video track.")
        }
    }

    mutating func recordHumanVerdict(_ verdict: HumanVerdict, in projectFolder: URL) throws {
        guard revealedAt == nil else {
            throw StudioError.message("The initial blind verdict is locked after treatments have been revealed.")
        }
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
        if verdict.decision != .inconclusive {
            let status = evidenceStatus(in: projectFolder)
            guard status.isComplete else {
                throw StudioError.message(
                    "Only an Inconclusive verdict can be saved until all required clips are recorded, "
                        + "verified on disk, and backed by verified training provenance."
                )
            }
            let missingSeeds = seeds.filter { verdict.seedChoices[$0] == nil }
            guard missingSeeds.isEmpty else {
                throw StudioError.message(
                    "Record a blind choice for every seed before saving a conclusive verdict."
                )
            }
        }
        var normalized = verdict
        normalized.recordedAt = Date(
            timeIntervalSince1970: verdict.recordedAt.timeIntervalSince1970.rounded(.towardZero)
        )
        humanVerdict = normalized
    }

    /// Re-validates a stored verdict on reopen so incomplete or altered evidence cannot stand as conclusive.
    func validatedHumanVerdict(given status: EvidenceStatus) -> HumanVerdict? {
        guard var verdict = humanVerdict else { return nil }
        if verdict.decision != .inconclusive, !status.isComplete {
            verdict.decision = .inconclusive
        }
        return verdict
    }

    func validatedHumanVerdict(in projectFolder: URL) -> HumanVerdict? {
        validatedHumanVerdict(given: evidenceStatus(in: projectFolder))
    }

    func effectiveDecision(in projectFolder: URL) -> OverallDecision? {
        validatedHumanVerdict(in: projectFolder)?.decision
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

    /// Repeatable blind reveal: refused until a human verdict is recorded and evidence is complete
    /// (preventing premature reveal on incomplete sets). Persists `revealedAt` to lock the blind verdict.
    mutating func reveal(in projectFolder: URL) throws -> [RevealedClip] {
        guard humanVerdict != nil else {
            throw StudioError.message("Record your blind human verdict before revealing treatments.")
        }
        if revealedAt == nil {
            guard evidenceStatus(in: projectFolder).isComplete else {
                throw StudioError.message(
                    "Record and verify all required clips with verified provenance before revealing treatments."
                )
            }
            revealedAt = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.towardZero))
        }
        return try revealedClips()
    }

    /// Read-only access to treatments once already revealed.
    func revealedClips() throws -> [RevealedClip] {
        guard humanVerdict != nil, revealedAt != nil else {
            throw StudioError.message("Record your blind human verdict and reveal treatments first.")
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

    /// Verifies evidence completeness and file digests using only blind presentation codes (never arm labels or paths).
    func evidenceStatus(in projectFolder: URL) -> EvidenceStatus {
        var reasons: [String] = []
        if case let .unknown(reason) = trainingProvenance {
            reasons.append(reason)
        }
        if !hasCompleteControlGroup {
            reasons.append("The control group is incomplete.")
        }
        var digestsByHash: [String: [String]] = [:]
        var digestOrder: [String] = []
        for seed in seeds {
            let seedClips = clips
                .filter { $0.seed == seed }
                .sorted { ($0.displayIndex, $0.presentationCode) < ($1.displayIndex, $1.presentationCode) }
            if Set(Arm.requiredControls).subtracting(seedClips.map(\.arm)).isEmpty == false {
                reasons.append("Seed \(seed) is missing a required control clip.")
            }
            for clip in seedClips {
                guard let recorded = clip.recordedOutput else {
                    reasons.append("Clip \(clip.presentationCode) (seed \(seed)) has not been recorded yet.")
                    continue
                }
                guard let url = ReferenceAssetPaths.confinedURL(
                          relativePath: recorded.relativePath, in: projectFolder, requireExisting: true
                      ),
                      (try? RunArtifacts.sha256(of: url)) == recorded.sha256,
                      (recorded.frameCount ?? 0) > 0, (recorded.width ?? 0) > 0, (recorded.height ?? 0) > 0
                else {
                    reasons.append(
                        "Clip \(clip.presentationCode) (seed \(seed)) is missing, unreadable, or changed on disk."
                    )
                    continue
                }
                if digestsByHash[recorded.sha256] == nil { digestOrder.append(recorded.sha256) }
                digestsByHash[recorded.sha256, default: []].append(clip.presentationCode)
            }
        }
        for hash in digestOrder {
            guard let codes = digestsByHash[hash], codes.count > 1 else { continue }
            reasons.append(
                "Clips \(codes.joined(separator: ", ")) share an identical file digest; preserved for inspection, "
                    + "but repeated outputs cannot establish independent evidence."
            )
        }
        return reasons.isEmpty ? .complete : .inconclusive(reasons: reasons)
    }
}
