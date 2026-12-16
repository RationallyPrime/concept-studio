import ConceptCore
import CryptoKit
import Foundation
import ImageIO
import PrevisCore
import ShotsMedia

extension FittingExam {
    /// Loads verified local training evidence for a fitting run, combining `FittingDataset` hashes,
    /// saved `FittingTrainingProvenance`, matching production assets, and caller-supplied seen names.
    static func loadTrainingEvidence(
        for run: TrainingRun,
        in projectFolder: URL,
        extraSeenPeople: [String] = [],
        extraSeenThings: [String] = [],
        productionAssets: [ProductionAsset] = [],
        productionDirectory: URL? = nil
    ) throws -> TrainingEvidence? {
        guard let digest = run.localInputDigest, !digest.isEmpty else { return nil }
        let dataset = try FittingDataset.load(in: projectFolder, digest: digest)
        guard let role = dataset.rows.first?.role, Kind(trainingRole: role) != nil else {
            throw StudioError.message("The fitting training set must use outfit or item pairs.")
        }
        var hashes: Set<String> = []
        var personHashes: Set<String> = []
        var refHashes: Set<String> = []
        for row in dataset.rows {
            let personDigest = try RunArtifacts.sha256(of: row.person)
            let refDigest = try RunArtifacts.sha256(of: row.reference)
            let targetDigest = try RunArtifacts.sha256(of: row.target)
            personHashes.insert(personDigest)
            refHashes.insert(refDigest)
            hashes.formUnion([personDigest, refDigest, targetDigest])
        }
        var seenPeople = Set(extraSeenPeople.map(normalizedIdentity).filter { !$0.isEmpty })
        var seenThings = Set(extraSeenThings.map(normalizedIdentity).filter { !$0.isEmpty })
        var seenAssetIDs: Set<UUID> = []
        if let provenance = FittingDataset.provenance(in: projectFolder, digest: digest) {
            seenPeople.formUnion(provenance.people.map(normalizedIdentity).filter { !$0.isEmpty })
            seenThings.formUnion(provenance.things.map(normalizedIdentity).filter { !$0.isEmpty })
            seenAssetIDs.formUnion(provenance.assetIDs)
        }
        if let prodDir = productionDirectory {
            for asset in productionAssets {
                let picDigests = Set(asset.pictures.compactMap { pic -> String? in
                    guard let url = try? pic.source(in: prodDir) else { return nil }
                    return try? RunArtifacts.sha256(of: url)
                })
                if asset.role == .character, !picDigests.isDisjoint(with: personHashes) {
                    seenAssetIDs.insert(asset.assetID)
                    seenPeople.formUnion([asset.name, asset.slug].map(normalizedIdentity).filter { !$0.isEmpty })
                }
                if asset.role == role, !picDigests.isDisjoint(with: refHashes) {
                    seenAssetIDs.insert(asset.assetID)
                    seenThings.formUnion([asset.name, asset.slug].map(normalizedIdentity).filter { !$0.isEmpty })
                }
            }
        }
        return TrainingEvidence(
            inputDigest: digest,
            trainingRole: role,
            trainingPairCount: dataset.rows.count,
            trainingImageDigests: hashes,
            seenPeople: seenPeople,
            seenThings: seenThings,
            seenAssetIDs: seenAssetIDs
        )
    }

    /// Plans and freezes a matched off/on blind fitting exam against a saved pruned Ref2VA run.
    static func plan(_ spec: PlanSpec) throws -> Self {
        guard spec.run.isFitting else {
            throw StudioError.message("A fitting exam requires a pruned Ref2VA fitting training run.")
        }
        let checkpoint = try LTXIdentityComparison.resolveVerifiedCheckpoint(
            run: spec.run, relativePath: spec.checkpointPath, modelLabel: "fitting"
        )
        let evidence = try spec.trainingEvidence ?? loadTrainingEvidence(
            for: spec.run,
            in: spec.projectFolder,
            extraSeenPeople: spec.extraSeenPeople,
            extraSeenThings: spec.extraSeenThings,
            productionAssets: spec.productionAssets,
            productionDirectory: spec.productionDirectory
        )
        try validateSpecBasics(spec, evidence: evidence)
        let examID = UUID()
        let examRoot = spec.projectFolder.standardizedFileURL
            .appendingPathComponent("results/\(folderName)/\(examID.uuidString)", isDirectory: true)
        let prepared = try prepareTransfers(
            spec: spec, examID: examID, checkpointDigest: checkpoint.sha256,
            evidence: evidence, examRoot: examRoot
        )
        let examDigest = try computeExamDigest(kind: spec.kind, seeds: spec.seeds, transfers: prepared)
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
        let exam = FittingExam(
            id: examID, createdAt: createdAt, runID: spec.run.runID,
            checkpointPath: spec.checkpointPath, checkpointDigest: checkpoint.sha256,
            kind: spec.kind, referenceOrder: spec.kind.referenceOrder,
            seeds: spec.seeds, frames: spec.frames, adapterStrength: spec.adapterStrength,
            blindSeed: spec.blindSeed, examDigest: examDigest,
            estimatedTotalUSD: estimatedUSD, trainingEvidence: evidence,
            transfers: assignedTransfers, blindPairs: blinds
        )
        try exam.verifyControlAlignment()
        return exam
    }
}

private extension FittingExam {
    struct SeenGuard {
        var people: Set<String>
        var things: Set<String>
        var digests: Set<String>
        var assetIDs: Set<UUID>
    }

    struct ValidatedCase {
        let spec: CaseSpec
        let customer: String
        let wearer: String?
        let thing: String
        let pose: String
        let prompt: String
        let personHash: String
        let referenceHash: String
        let targetHash: String?
    }

    struct Ref2VAGraphSpec {
        let runName: String
        let seed: Int
        let frames: Int
        let prompt: String
        let referenceSections: String
        let personFilename: String
        let secondaryFilename: String
        let adapterName: String?
        let adapterStrength: Double
    }

    static func validateSpecBasics(_ spec: PlanSpec, evidence: TrainingEvidence?) throws {
        guard !spec.seeds.isEmpty, Set(spec.seeds).count == spec.seeds.count,
              spec.seeds.allSatisfy({ $0 >= 0 }) else {
            throw StudioError.message("Provide one or more unique non-negative seeds for matched off/on takes.")
        }
        guard FrameGrid.isValid(spec.frames), spec.frames <= ShotPlan.frameCount(seconds: ShotRecipe.clipLimit) else {
            throw StudioError.message("Choose a valid H3 clip frame count (5, 22, 39, 56, 73… up to 15 s).")
        }
        guard spec.adapterStrength.isFinite, spec.adapterStrength > 0 else {
            throw StudioError.message("Provide a positive adapter strength.")
        }
        guard !spec.cases.isEmpty else {
            throw StudioError.message("Add at least one paired example before planning a fitting exam.")
        }
        if let evidence, evidence.trainingRole != spec.kind.secondaryRole {
            throw StudioError.message(
                "This adapter was trained on \(evidence.trainingRole.displayName) pairs; "
                    + "an exam must use the same role."
            )
        }
        guard spec.cases.contains(where: \.isHeldOut) else {
            throw StudioError.message(
                "X09 requires at least one held-out unseen example; training-only exams cannot measure transfer."
            )
        }
        guard let evidence, evidence.trainingPairCount > 0, !evidence.trainingImageDigests.isEmpty else {
            throw StudioError.message(
                "Verified local fitting training evidence is required before any pair can be marked held-out."
            )
        }
        guard !evidence.seenPeople.isEmpty, !evidence.seenThings.isEmpty else {
            throw StudioError.message(
                "List the training people and \(spec.kind.secondaryRole.displayName.lowercased())s "
                    + "so held-out pairs can be checked beyond image digests."
            )
        }
    }

    static func prepareTransfers(
        spec: PlanSpec, examID: UUID, checkpointDigest: String,
        evidence: TrainingEvidence?, examRoot: URL
    ) throws -> [Transfer] {
        let rawItems = try validateCases(spec: spec, evidence: evidence)
        let refsDir = examRoot.appendingPathComponent("references", isDirectory: true)
        let targetsDir = examRoot.appendingPathComponent("targets", isDirectory: true)
        try FileManager.default.createDirectory(at: refsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetsDir, withIntermediateDirectories: true)
        let cockpit = try H3CockpitGraph.bundled()
        return try rawItems.enumerated().map { index, entry in
            try buildTransfer(
                index: index, entry: entry, spec: spec, examID: examID,
                checkpointDigest: checkpointDigest, cockpit: cockpit,
                dirs: (refsDir, targetsDir)
            )
        }
    }

    static func collectSeenGuard(spec: PlanSpec, evidence: TrainingEvidence?) throws -> SeenGuard {
        var guardSet = SeenGuard(
            people: evidence?.seenPeople ?? [],
            things: evidence?.seenThings ?? [],
            digests: evidence?.trainingImageDigests ?? [],
            assetIDs: evidence?.seenAssetIDs ?? []
        )
        for item in spec.cases where !item.isHeldOut {
            guardSet.people.insert(normalizedIdentity(item.customer))
            if let wearer = item.wearer { guardSet.people.insert(normalizedIdentity(wearer)) }
            guardSet.things.insert(normalizedIdentity(item.thing))
            if let id = item.personAssetID { guardSet.assetIDs.insert(id) }
            if let id = item.referenceAssetID { guardSet.assetIDs.insert(id) }
            try guardSet.digests.insert(validatedSingleImageHash(item.personPhoto, label: "person"))
            try guardSet.digests.insert(
                validatedSingleImageHash(item.referencePhoto, label: spec.kind.secondaryRole.rawValue)
            )
        }
        guardSet.people.remove("")
        guardSet.things.remove("")
        return guardSet
    }

    static func validateCases(spec: PlanSpec, evidence: TrainingEvidence?) throws -> [ValidatedCase] {
        let seenGuard = try collectSeenGuard(spec: spec, evidence: evidence)
        var seenSignatures: Set<String> = []
        var seenDigestPairs: Set<String> = []
        var referenceDigests: Set<String> = []
        var targetDigests: Set<String> = []
        var validated: [ValidatedCase] = []

        for item in spec.cases {
            let entry = try validateSingleCase(
                item, kind: spec.kind, seenGuard: seenGuard,
                referenceDigests: referenceDigests, targetDigests: targetDigests
            )
            let sig = [
                normalizedIdentity(entry.customer),
                normalizedIdentity(entry.wearer ?? ""),
                normalizedIdentity(entry.thing),
                normalizedIdentity(entry.pose),
            ].joined(separator: "|")
            let digestSig = [entry.personHash, entry.referenceHash, normalizedIdentity(entry.pose)]
                .joined(separator: "|")
            guard seenSignatures.insert(sig).inserted, seenDigestPairs.insert(digestSig).inserted else {
                throw StudioError.message(
                    "Duplicate paired exam example rejected (\(entry.customer) · \(entry.thing) · \(entry.pose))."
                )
            }
            referenceDigests.insert(entry.personHash)
            referenceDigests.insert(entry.referenceHash)
            if let tHash = entry.targetHash { targetDigests.insert(tHash) }
            validated.append(entry)
        }
        return validated
    }

    static func validateSingleCase(
        _ item: CaseSpec, kind: Kind, seenGuard: SeenGuard,
        referenceDigests: Set<String>, targetDigests: Set<String>
    ) throws -> ValidatedCase {
        let customer = item.customer.trimmingCharacters(in: .whitespacesAndNewlines)
        let thing = item.thing.trimmingCharacters(in: .whitespacesAndNewlines)
        let pose = item.pose.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = item.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let wearer = item.wearer?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !customer.isEmpty, !thing.isEmpty, !pose.isEmpty, !prompt.isEmpty else {
            throw StudioError.message("Every exam pair needs customer, outfit/prop, pose, and reviewed prompt.")
        }
        if kind == .outfit {
            guard let wearer, !wearer.isEmpty, normalizedIdentity(wearer) != normalizedIdentity(customer) else {
                throw StudioError.message("An outfit exam pair requires a catalogue wearer distinct from the customer.")
            }
        } else if wearer?.isEmpty == false {
            throw StudioError.message("A \(kind.displayName.lowercased()) exam pair has no catalogue wearer.")
        }
        let pHash = try validatedSingleImageHash(item.personPhoto, label: "person")
        let rHash = try validatedSingleImageHash(item.referencePhoto, label: kind.secondaryRole.rawValue)
        guard pHash != rHash else {
            throw StudioError.message("Person and \(kind.secondaryRole.rawValue) reference photos must differ.")
        }
        let tHash = try item.targetPhoto.map { try validatedSingleImageHash($0, label: "target") }
        if let tHash, tHash == pHash || tHash == rHash || referenceDigests.contains(tHash)
            || targetDigests.contains(tHash) {
            throw StudioError.message("Target photo must be unique and cannot appear among any reference photos.")
        }
        guard !targetDigests.contains(pHash), !targetDigests.contains(rHash) else {
            throw StudioError.message("A target judging photo cannot be reused as a model reference.")
        }
        let entry = ValidatedCase(
            spec: item, customer: customer, wearer: wearer, thing: thing, pose: pose,
            prompt: prompt, personHash: pHash, referenceHash: rHash, targetHash: tHash
        )
        if item.isHeldOut { try verifyHeldOutSeparation(entry, seen: seenGuard) }
        return entry
    }

    static func verifyHeldOutSeparation(_ entry: ValidatedCase, seen: SeenGuard) throws {
        if seen.digests.contains(entry.personHash) || seen.digests.contains(entry.referenceHash)
            || entry.targetHash.map({ seen.digests.contains($0) }) == true {
            throw StudioError.message(
                "Held-out exam pair reuses a training image digest. Exclude training photos from held-out pairs."
            )
        }
        if entry.spec.personAssetID.map({ seen.assetIDs.contains($0) }) == true
            || entry.spec.referenceAssetID.map({ seen.assetIDs.contains($0) }) == true {
            throw StudioError.message(
                "Held-out exam pair reuses an asset trained in this run. Use unseen assets or mark it as Trained."
            )
        }
        let personStem = normalizedIdentity(entry.spec.personPhoto.deletingPathExtension().lastPathComponent)
        let refStem = normalizedIdentity(entry.spec.referencePhoto.deletingPathExtension().lastPathComponent)
        if seen.people.contains(normalizedIdentity(entry.customer)) || seen.people.contains(personStem)
            || entry.wearer.map({ seen.people.contains(normalizedIdentity($0)) }) == true {
            throw StudioError.message(
                "Held-out pair “\(entry.customer)” matches a seen training identity. "
                    + "Use an unseen person or mark this pair as Trained."
            )
        }
        if seen.things.contains(normalizedIdentity(entry.thing)) || seen.things.contains(refStem) {
            throw StudioError.message(
                "Held-out pair “\(entry.thing)” matches a seen training outfit/prop. "
                    + "Use an unseen outfit/prop or mark this pair as Trained."
            )
        }
    }

    static func buildTransfer(
        index: Int, entry: ValidatedCase, spec: PlanSpec, examID: UUID,
        checkpointDigest: String, cockpit: H3CockpitGraph, dirs: (refs: URL, targets: URL)
    ) throws -> Transfer {
        let transferID = String(format: "t%03d", index + 1)
        let person = try retainPhoto(
            entry.spec.personPhoto, digest: entry.personHash,
            in: dirs.refs, prefix: "\(transferID)-1-character", projectFolder: spec.projectFolder
        )
        let second = try retainPhoto(
            entry.spec.referencePhoto, digest: entry.referenceHash,
            in: dirs.refs, prefix: "\(transferID)-2-\(spec.kind.secondaryRole.rawValue)",
            projectFolder: spec.projectFolder
        )
        let target = try entry.spec.targetPhoto.flatMap { url in
            try entry.targetHash.map { hash in
                try retainPhoto(
                    url,
                    digest: hash,
                    in: dirs.targets,
                    prefix: "target",
                    projectFolder: spec.projectFolder
                )
            }
        }
        let roles = [ReferenceAssetRole.character.rawValue, spec.kind.secondaryRole.rawValue]
        let orderedPaths = [person.relativePath, second.relativePath]
        let refSections = sharedReferenceSections(
            customer: entry.customer, thing: entry.thing, role: spec.kind.secondaryRole
        )
        let personExt = URL(fileURLWithPath: person.relativePath).pathExtension
        let secondExt = URL(fileURLWithPath: second.relativePath).pathExtension
        let takes = try spec.seeds.flatMap { seed in
            try Arm.allCases.map { arm -> PlannedTake in
                let takeID = "\(transferID)-s\(seed)-\(arm.rawValue)"
                let graph = try buildRef2VAGraph(
                    cockpit: cockpit,
                    spec: Ref2VAGraphSpec(
                        runName: "\(examID.uuidString)-\(takeID)", seed: seed, frames: spec.frames,
                        prompt: entry.prompt, referenceSections: refSections,
                        personFilename: "\(person.sha256).\(personExt)",
                        secondaryFilename: "\(second.sha256).\(secondExt)",
                        adapterName: arm == .on ? "conceptstudio/\(checkpointDigest).safetensors" : nil,
                        adapterStrength: spec.adapterStrength
                    )
                )
                return PlannedTake(
                    id: takeID, transferID: transferID, seed: seed, arm: arm, blindCode: "",
                    ref2vaRequest: Ref2VARequest(
                        checkpointModel: ShotPlan.referenceCheckpoint, partition: FittingDataset.partition,
                        seed: seed, frames: spec.frames,
                        adapterPath: arm == .on ? spec.checkpointPath : nil,
                        adapterDigest: arm == .on ? checkpointDigest : nil,
                        adapterStrength: arm == .on ? spec.adapterStrength : nil,
                        referenceSections: refSections, prompt: entry.prompt,
                        orderedRoles: roles, orderedReferencePaths: orderedPaths,
                        targetExcludedFromModel: true, graphJSON: JSONValue.object(graph).pythonDumpsData()
                    )
                )
            }
        }
        return Transfer(
            id: transferID, customer: entry.customer, wearer: entry.wearer,
            thing: entry.thing, pose: entry.pose, isHeldOut: entry.spec.isHeldOut,
            personReference: person, secondaryReference: second,
            judgingTarget: target, prompt: entry.prompt, takes: takes
        )
    }

    static func sharedReferenceSections(customer: String, thing: String, role: ReferenceAssetRole) -> String {
        var numbering = ReferenceGroupNumbering()
        let personNum = numbering.next(role: .character, entries: [.image])
        let secondNum = numbering.next(role: role, entries: [.image])
        let personGroup = ShotReferenceMap.Group(
            slug: "character", name: customer, role: .character,
            roleID: personNum.roleID, subjectID: personNum.subjectID,
            subjectTag: personNum.subjectID.map { "<Subject \($0)>" },
            roleAlias: ReferenceAssetRole.character.aliasTag(roleID: personNum.roleID),
            tags: personNum.tags, mediaKinds: [.image], description: ""
        )
        let secondGroup = ShotReferenceMap.Group(
            slug: role.rawValue, name: thing, role: role,
            roleID: secondNum.roleID, subjectID: secondNum.subjectID,
            subjectTag: secondNum.subjectID.map { "<Subject \($0)>" },
            roleAlias: role.aliasTag(roleID: secondNum.roleID),
            tags: secondNum.tags, mediaKinds: [.image], description: ""
        )
        let map = ShotReferenceMap(groups: [personGroup, secondGroup], pictureCount: 2, allowRawPromptRequired: true)
        return ShotPromptCompiler.sharedReferenceSections(for: map).joined(separator: "\n\n")
    }

    static func buildRef2VAGraph(cockpit: H3CockpitGraph, spec: Ref2VAGraphSpec) throws -> JSONObject {
        let seconds = Double(spec.frames) / Double(FrameGrid.fps)
        let box: JSONObject = ["text": .string(spec.prompt), "seconds": .double(seconds), "seed_offset": .int(0)]
        var overrides: H3CockpitGraph.Overrides = [
            .init(node: "15", input: "run_name"): .string(spec.runName),
            .init(node: "15", input: "next_free"): .bool(false),
            .init(node: "71", input: "if_exists"): .string("error"),
            .init(node: "27", input: "continuity"): .string("one take"),
            .init(node: "41", input: "unet_name"): .string(ShotPlan.referenceCheckpoint),
            .init(node: "92", input: "image"): .string(spec.personFilename),
            .init(node: "94", input: "image"): .string(spec.secondaryFilename),
            .init(node: "35", input: "reference_sections"): .string(spec.referenceSections),
            .init(node: "35", input: "shots_json"): .string(JSONValue.array([.object(box)]).pythonDumps()),
        ]
        let loraRows: [JSONValue] = if let adapterName = spec.adapterName {
            [.object([
                "active": .bool(true), "name": .string(adapterName),
                "strength": .double(spec.adapterStrength), "clipStrength": .double(spec.adapterStrength),
            ])]
        } else {
            []
        }
        for (socket, value) in try cockpit.coupledLoRAValues(
            at: CockpitLoRAValues.rows, value: .array(loraRows), overrides: overrides
        ) {
            overrides[socket] = value
        }
        let branches: Set<H3CockpitGraph.Branch> = [
            .manualPrompts, .sparseAttention, .feta, .nag, .reference1, .reference2,
        ]
        let form = H3CockpitGraph.Inputs(scene: spec.prompt, seconds: seconds, shotCount: 1, seed: spec.seed)
        let nodes = try cockpit.prompt(for: form, stage: .generateOnly, branches: branches, overrides: overrides)
        try H3CockpitGraph.checkStockSampling(in: nodes)
        return nodes
    }

    static func validatedSingleImageHash(_ url: URL, label: String) throws -> String {
        let resolved = url.resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: resolved.path),
              let source = CGImageSourceCreateWithURL(resolved as CFURL, nil),
              CGImageSourceGetCount(source) == 1 else {
            throw StudioError.message("Choose a valid single still image for the \(label) slot.")
        }
        return try RunArtifacts.sha256(of: resolved)
    }

    static func retainPhoto(
        _ sourceURL: URL, digest: String, in folder: URL, prefix: String, projectFolder: URL
    ) throws -> RetainedMedia {
        let resolved = sourceURL.resolvingSymlinksInPath()
        let rawExt = resolved.pathExtension.lowercased()
        let ext = rawExt.isEmpty || !rawExt.allSatisfy(\.isASCII) ? "png" : rawExt
        let destination = folder.appendingPathComponent("\(prefix)-\(digest.prefix(12)).\(ext)")
        try AtomicFile.write(Data(contentsOf: resolved), to: destination)
        let relative = try ComputeJobRequest.relative(destination, within: projectFolder)
        return RetainedMedia(name: resolved.lastPathComponent, relativePath: relative, sha256: digest)
    }

    static func computeExamDigest(kind: Kind, seeds: [Int], transfers: [Transfer]) throws -> String {
        let payload = canonicalExamJSONObject(kind: kind, seeds: seeds, transfers: transfers)
        let digest = SHA256.hash(data: Data(JSONValue.object(payload).compactSortedJSON().utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func assignBlindCodes(
        transfers: [Transfer], examDigest: String, blindSeed: UInt64
    ) -> ([BlindPair], [Transfer]) {
        var rng = SeededSplitMix64(state: blindSeed ^ fnv1a64(examDigest))
        let prefix = String(
            SHA256.hash(data: Data("\(examDigest):\(blindSeed)".utf8))
                .map { String(format: "%02x", $0) }.joined().prefix(12)
        )
        var pairRefs: [(transferIndex: Int, seed: Int)] = []
        for (index, transfer) in transfers.enumerated() {
            for seed in Array(Set(transfer.takes.map(\.seed))).sorted() {
                pairRefs.append((index, seed))
            }
        }
        rng.shuffle(&pairRefs)
        var codes = (0 ..< (2 * pairRefs.count)).map { String(format: "%@-%04d", prefix, $0) }
        rng.shuffle(&codes)
        var updated = transfers
        var blinds: [BlindPair] = []
        for (offset, ref) in pairRefs.enumerated() {
            var indices = updated[ref.transferIndex].takes.indices.filter {
                updated[ref.transferIndex].takes[$0].seed == ref.seed
            }
            rng.shuffle(&indices)
            let leftCode = codes.removeLast(), rightCode = codes.removeLast()
            let leftTake = updated[ref.transferIndex].takes[indices[0]]
            let rightTake = updated[ref.transferIndex].takes[indices[1]]
            updated[ref.transferIndex].takes[indices[0]] = PlannedTake(
                id: leftTake.id, transferID: leftTake.transferID, seed: leftTake.seed,
                arm: leftTake.arm, blindCode: leftCode, ref2vaRequest: leftTake.ref2vaRequest,
                clientID: leftTake.clientID, promptID: leftTake.promptID, submittedAt: leftTake.submittedAt,
                recordedOutput: leftTake.recordedOutput
            )
            updated[ref.transferIndex].takes[indices[1]] = PlannedTake(
                id: rightTake.id, transferID: rightTake.transferID, seed: rightTake.seed,
                arm: rightTake.arm, blindCode: rightCode, ref2vaRequest: rightTake.ref2vaRequest,
                clientID: rightTake.clientID, promptID: rightTake.promptID, submittedAt: rightTake.submittedAt,
                recordedOutput: rightTake.recordedOutput
            )
            blinds.append(BlindPair(
                pair: offset + 1, left: leftCode, right: rightCode,
                judgingTargetPath: updated[ref.transferIndex].judgingTarget?.relativePath
            ))
        }
        return (blinds, updated)
    }

    static func fnv1a64(_ text: String) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return hash
    }
}

private struct SeededSplitMix64 {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func shuffle(_ array: inout [some Any]) {
        guard array.count > 1 else { return }
        for index in stride(from: array.count - 1, through: 1, by: -1) {
            let swapIndex = Int(next() % UInt64(index + 1))
            if index != swapIndex { array.swapAt(index, swapIndex) }
        }
    }
}
