import ConceptCore
import CryptoKit
import Foundation
import ImageIO
import ShotsMedia

/// Studio-side blind exam contract for a saved pruned Ref2VA fitting adapter (`KRA-1594 · F51`).
/// Connects `pod/scripts/fitting_exam.py` (`plan`, `blind`, `tally`) to Studio's Ref2VA reference
/// ordering (`character` first, then `outfit` / `room` / `object`), keeps target photographs strictly
/// for human judging (never fed to the model or published), quotes all matched off/on control takes
/// up front, supports reopening partial exams, separates held-out and seen tallies, and rejects
/// duplicate/leaked pairs and incomplete reports without ever labeling appearance as sizing advice.
struct FittingExam: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, CaseIterable, Equatable, Sendable {
        case outfit
        case room
        case object

        var referenceOrder: [String] {
            switch self {
            case .outfit: ["customer", "outfit on the wearer"]
            case .room: ["customer", "room"]
            case .object: ["customer", "object"]
            }
        }

        var secondaryRole: ReferenceAssetRole {
            switch self {
            case .outfit: .outfit
            case .room: .location
            case .object: .item
            }
        }
    }

    enum Check: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
        case shoulders
        case limbs
        case identity
        case motion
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

    /// Frozen Ref2VA render contract for one control take.
    /// Carries ONLY the ordered reference pictures (`[character, secondary]`); never the human-judging target.
    struct Ref2VARequest: Codable, Equatable, Sendable {
        let partition: String
        let seed: Int
        let frames: Int
        let adapterPath: String?
        let adapterDigest: String?
        let adapterStrength: Double?
        let prompt: String
        let orderedRoles: [String]
        let orderedReferencePaths: [String]
        let targetExcludedFromModel: Bool
    }

    struct PlannedTake: Codable, Equatable, Identifiable, Sendable {
        let id: String
        let transferID: String
        let seed: Int
        let arm: Arm
        let blindCode: String
        let ref2vaRequest: Ref2VARequest
        var recordedOutput: RecordedOutput?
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
        var trainingDigests: Set<String>?
        var blindSeed: UInt64 = 1
        var hourlyRateUSD: Double?
        var estimatedSecondsPerTake: Double?
    }

    static let currentVersion = 1
    static let folderName = "fitting-exams"
    static let limitsNotice =
        "Blind preference and listed checks only. Nothing here measures whether a garment "
            + "would fit a person, and stills cannot judge motion."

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
        return base + cost + " No paid render starts automatically and no checkpoint is published."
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
        let base = projectFolder.standardizedFileURL
            .appendingPathComponent("results", isDirectory: true)
            .appendingPathComponent(Self.folderName, isDirectory: true)
        let dir = base.appendingPathComponent(id.uuidString, isDirectory: true)
        guard dir.path.hasPrefix(base.path + "/") else {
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
        let data = try encoder.encode(self)
        try AtomicFile.write(data, to: dir.appendingPathComponent("exam-state.json"))
    }

    static func load(from fileURL: URL) throws -> Self {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try decoder.decode(Self.self, from: Data(contentsOf: fileURL))
    }

    static func loadAll(in projectFolder: URL) throws -> [Self] {
        let root = projectFolder.standardizedFileURL
            .appendingPathComponent("results", isDirectory: true)
            .appendingPathComponent(folderName, isDirectory: true)
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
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
}

extension FittingExam {
    /// Plans and freezes a matched off/on blind fitting exam against a saved pruned Ref2VA run.
    /// Rejects non-fitting runs, modified checkpoints, duplicate/leaked pairs, target leakage into
    /// references, or missing held-out coverage before retaining any bytes or creating requests.
    static func plan(_ spec: PlanSpec) throws -> Self {
        let checkpointDigest = try verifyFittingCheckpoint(spec)
        try validateSpecBasics(spec)
        let trainingDigests = try loadTrainingDigests(spec)
        let examID = UUID()
        let examRoot = spec.projectFolder.standardizedFileURL
            .appendingPathComponent("results/\(folderName)/\(examID.uuidString)", isDirectory: true)
        let prepared = try prepareTransfers(
            spec: spec, checkpointDigest: checkpointDigest, trainingDigests: trainingDigests, examRoot: examRoot
        )
        let examDigest = try computeExamDigest(
            kind: spec.kind, seeds: spec.seeds, transfers: prepared
        )
        let (blinds, assignedTransfers) = assignBlindCodes(
            transfers: prepared, examDigest: examDigest, blindSeed: spec.blindSeed
        )
        let totalTakeCount = assignedTransfers.reduce(0) { $0 + $1.takes.count }
        let estimatedUSD: Double? = if let rate = spec.hourlyRateUSD, let seconds = spec.estimatedSecondsPerTake,
                                       rate.isFinite, rate > 0, seconds.isFinite, seconds > 0 {
            (Double(totalTakeCount) * seconds / 3600.0) * rate
        } else {
            nil
        }
        let createdAt = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.towardZero))
        return FittingExam(
            id: examID,
            createdAt: createdAt,
            runID: spec.run.runID,
            checkpointPath: spec.checkpointPath,
            checkpointDigest: checkpointDigest,
            kind: spec.kind,
            referenceOrder: spec.kind.referenceOrder,
            seeds: spec.seeds,
            frames: spec.frames,
            adapterStrength: spec.adapterStrength,
            blindSeed: spec.blindSeed,
            examDigest: examDigest,
            estimatedTotalUSD: estimatedUSD,
            transfers: assignedTransfers,
            blindPairs: blinds
        )
    }

    private static func verifyFittingCheckpoint(_ spec: PlanSpec) throws -> String {
        guard spec.run.isFitting else {
            throw StudioError.message("A fitting exam requires a pruned Ref2VA fitting training run.")
        }
        guard let savedFolder = spec.run.localSavedFolder else {
            throw StudioError.message("Retrieve the fitting run's saved checkpoint locally before planning an exam.")
        }
        let cleanPath = spec.checkpointPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPath.isEmpty, cleanPath.hasSuffix(".safetensors") else {
            throw StudioError.message("Choose a saved .safetensors checkpoint from this fitting run.")
        }
        let file = URL(fileURLWithPath: savedFolder).appendingPathComponent(cleanPath).standardizedFileURL
        guard file.path.hasPrefix(URL(fileURLWithPath: savedFolder).standardizedFileURL.path + "/"),
              FileManager.default.fileExists(atPath: file.path) else {
            throw StudioError.message("The selected fitting checkpoint is missing on disk.")
        }
        let actualDigest = try RunArtifacts.sha256(of: file)
        if let pinned = spec.run.checkpoints.first(where: { $0.path == cleanPath }) ?? spec.run.retrievedCheckpoint,
           !pinned.sha256.isEmpty, pinned.sha256 != actualDigest {
            throw StudioError.message(
                "The saved fitting checkpoint bytes changed on disk and no longer match the pinned digest."
            )
        }
        return actualDigest
    }

    private static func validateSpecBasics(_ spec: PlanSpec) throws {
        guard !spec.seeds.isEmpty, Set(spec.seeds).count == spec.seeds.count,
              spec.seeds.allSatisfy({ $0 >= 0 }) else {
            throw StudioError.message("Provide one or more unique non-negative seeds for matched off/on takes.")
        }
        guard spec.frames >= 1, spec.adapterStrength.isFinite, spec.adapterStrength > 0 else {
            throw StudioError.message("Provide a valid frame count and positive adapter strength.")
        }
        guard !spec.cases.isEmpty else {
            throw StudioError.message("Add at least one paired example before planning a fitting exam.")
        }
        guard spec.cases.contains(where: \.isHeldOut) else {
            throw StudioError.message(
                "X09 requires at least one held-out unseen example; training-only exams cannot measure transfer."
            )
        }
    }

    private static func loadTrainingDigests(_ spec: PlanSpec) throws -> Set<String> {
        if let provided = spec.trainingDigests { return provided }
        guard let digest = spec.run.localInputDigest, !digest.isEmpty else { return [] }
        let dataset = try FittingDataset.load(in: spec.projectFolder, digest: digest)
        var hashes: Set<String> = []
        for row in dataset.rows {
            try hashes.insert(RunArtifacts.sha256(of: row.person))
            try hashes.insert(RunArtifacts.sha256(of: row.reference))
            try hashes.insert(RunArtifacts.sha256(of: row.target))
        }
        return hashes
    }

    private struct ValidatedCase {
        let spec: CaseSpec
        let personHash: String
        let referenceHash: String
        let targetHash: String?
    }

    private static func prepareTransfers(
        spec: PlanSpec,
        checkpointDigest: String,
        trainingDigests: Set<String>,
        examRoot: URL
    ) throws -> [Transfer] {
        let rawItems = try validateCases(spec: spec, trainingDigests: trainingDigests)
        let refsDir = examRoot.appendingPathComponent("references", isDirectory: true)
        let targetsDir = examRoot.appendingPathComponent("targets", isDirectory: true)
        try FileManager.default.createDirectory(at: refsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetsDir, withIntermediateDirectories: true)
        return try rawItems.enumerated().map { index, entry in
            try buildTransfer(
                index: index, entry: entry, spec: spec, checkpointDigest: checkpointDigest,
                refsDir: refsDir, targetsDir: targetsDir
            )
        }
    }

    private static func validateCases(spec: PlanSpec, trainingDigests: Set<String>) throws -> [ValidatedCase] {
        var seenSignatures: Set<String> = []
        var seenDigestPairs: Set<String> = []
        var referenceDigests: Set<String> = []
        var targetDigests: Set<String> = []
        var rawItems: [ValidatedCase] = []

        for item in spec.cases {
            let customer = item.customer.trimmingCharacters(in: .whitespacesAndNewlines)
            let thing = item.thing.trimmingCharacters(in: .whitespacesAndNewlines)
            let pose = item.pose.trimmingCharacters(in: .whitespacesAndNewlines)
            let prompt = item.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            let wearer = item.wearer?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !customer.isEmpty, !thing.isEmpty, !pose.isEmpty, !prompt.isEmpty else {
                throw StudioError.message("Every exam pair needs customer, item/outfit, pose, and reviewed prompt.")
            }
            if spec.kind == .outfit {
                guard let wearer, !wearer.isEmpty, wearer != customer else {
                    throw StudioError.message(
                        "An outfit exam pair requires a catalogue wearer distinct from the customer."
                    )
                }
            } else if wearer?.isEmpty == false {
                throw StudioError.message("A \(spec.kind.rawValue) exam pair does not have a catalogue wearer.")
            }
            let pHash = try validatedSingleImageHash(item.personPhoto, label: "person")
            let rHash = try validatedSingleImageHash(item.referencePhoto, label: spec.kind.secondaryRole.rawValue)
            guard pHash != rHash else {
                throw StudioError.message("Person and \(spec.kind.rawValue) reference photos must be distinct.")
            }
            let tHash = try item.targetPhoto.map { try validatedSingleImageHash($0, label: "target") }
            if let tHash {
                guard tHash != pHash, tHash != rHash, !referenceDigests.contains(tHash),
                      !targetDigests.contains(tHash) else {
                    throw StudioError.message(
                        "Target photo must be unique and cannot appear among any reference photos."
                    )
                }
            }
            guard !targetDigests.contains(pHash), !targetDigests.contains(rHash) else {
                throw StudioError.message("A target judging photo cannot be reused as a model reference.")
            }
            if item.isHeldOut,
               trainingDigests.contains(pHash) || trainingDigests.contains(rHash)
               || tHash.map({ trainingDigests.contains($0) }) == true {
                throw StudioError.message(
                    "Held-out exam pair reuses a training image digest. Exclude training photos from held-out pairs."
                )
            }
            let sig = [customer, wearer ?? "", thing, pose].joined(separator: "|")
            let digestSig = [pHash, rHash, pose].joined(separator: "|")
            guard seenSignatures.insert(sig).inserted, seenDigestPairs.insert(digestSig).inserted else {
                throw StudioError.message("Duplicate paired exam example rejected (\(customer) · \(thing) · \(pose)).")
            }
            referenceDigests.insert(pHash)
            referenceDigests.insert(rHash)
            if let tHash { targetDigests.insert(tHash) }
            rawItems.append(ValidatedCase(spec: item, personHash: pHash, referenceHash: rHash, targetHash: tHash))
        }
        return rawItems
    }

    private static func buildTransfer(
        index: Int,
        entry: ValidatedCase,
        spec: PlanSpec,
        checkpointDigest: String,
        refsDir: URL,
        targetsDir: URL
    ) throws -> Transfer {
        let transferID = String(format: "t%03d", index + 1)
        let person = try retainPhoto(
            entry.spec.personPhoto, digest: entry.personHash,
            in: refsDir, prefix: "\(transferID)-1-character", projectFolder: spec.projectFolder
        )
        let second = try retainPhoto(
            entry.spec.referencePhoto, digest: entry.referenceHash,
            in: refsDir, prefix: "\(transferID)-2-\(spec.kind.secondaryRole.rawValue)",
            projectFolder: spec.projectFolder
        )
        let target = try entry.spec.targetPhoto.flatMap { url in
            try entry.targetHash.map { hash in
                try retainPhoto(
                    url, digest: hash, in: targetsDir,
                    prefix: "target", projectFolder: spec.projectFolder
                )
            }
        }
        let roles = [ReferenceAssetRole.character.rawValue, spec.kind.secondaryRole.rawValue]
        let orderedPaths = [person.relativePath, second.relativePath]
        let cleanPrompt = entry.spec.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let takes = spec.seeds.flatMap { seed in
            Arm.allCases.map { arm in
                PlannedTake(
                    id: "\(transferID)-s\(seed)-\(arm.rawValue)",
                    transferID: transferID,
                    seed: seed,
                    arm: arm,
                    blindCode: "",
                    ref2vaRequest: Ref2VARequest(
                        partition: FittingDataset.partition,
                        seed: seed,
                        frames: spec.frames,
                        adapterPath: arm == .on ? spec.checkpointPath : nil,
                        adapterDigest: arm == .on ? checkpointDigest : nil,
                        adapterStrength: arm == .on ? spec.adapterStrength : nil,
                        prompt: cleanPrompt,
                        orderedRoles: roles,
                        orderedReferencePaths: orderedPaths,
                        targetExcludedFromModel: true
                    )
                )
            }
        }
        return Transfer(
            id: transferID,
            customer: entry.spec.customer.trimmingCharacters(in: .whitespacesAndNewlines),
            wearer: entry.spec.wearer?.trimmingCharacters(in: .whitespacesAndNewlines),
            thing: entry.spec.thing.trimmingCharacters(in: .whitespacesAndNewlines),
            pose: entry.spec.pose.trimmingCharacters(in: .whitespacesAndNewlines),
            isHeldOut: entry.spec.isHeldOut,
            personReference: person,
            secondaryReference: second,
            judgingTarget: target,
            prompt: cleanPrompt,
            takes: takes
        )
    }

    private static func validatedSingleImageHash(_ url: URL, label: String) throws -> String {
        let resolved = url.resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: resolved.path),
              let source = CGImageSourceCreateWithURL(resolved as CFURL, nil),
              CGImageSourceGetCount(source) == 1 else {
            throw StudioError.message("Choose a valid single still image for the \(label) slot.")
        }
        return try RunArtifacts.sha256(of: resolved)
    }

    private static func retainPhoto(
        _ sourceURL: URL,
        digest: String,
        in folder: URL,
        prefix: String,
        projectFolder: URL
    ) throws -> RetainedMedia {
        let resolved = sourceURL.resolvingSymlinksInPath()
        let rawExt = resolved.pathExtension.lowercased()
        let ext = rawExt.isEmpty || !rawExt.allSatisfy(\.isASCII) ? "png" : rawExt
        let destination = folder.appendingPathComponent("\(prefix)-\(digest.prefix(12)).\(ext)")
        let bytes = try Data(contentsOf: resolved)
        try AtomicFile.write(bytes, to: destination)
        let relative = try ComputeJobRequest.relative(destination, within: projectFolder)
        return RetainedMedia(name: resolved.lastPathComponent, relativePath: relative, sha256: digest)
    }

    static func computeExamDigest(kind: Kind, seeds: [Int], transfers: [Transfer]) throws -> String {
        let payload = canonicalExamJSONObject(kind: kind, seeds: seeds, transfers: transfers)
        let canonical = JSONValue.object(payload).compactSortedJSON()
        let digest = SHA256.hash(data: Data(canonical.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
