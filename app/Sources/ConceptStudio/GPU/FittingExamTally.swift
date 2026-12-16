import ConceptCore
import CryptoKit
import Foundation
import ImageIO
import ShotsMedia

extension FittingExam {
    struct CheckTally: Codable, Equatable, Sendable {
        var passed: Int
        var total: Int
    }

    struct GroupTally: Codable, Equatable, Sendable {
        var pairs: Int
        var preferredOff: Int
        var preferredOn: Int
        var neither: Int
        var rejectedOff: Int
        var rejectedOn: Int
        var checksOff: [Check: CheckTally]
        var checksOn: [Check: CheckTally]

        static var empty: Self {
            let zero = Dictionary(uniqueKeysWithValues: Check.allCases.map { ($0, CheckTally(passed: 0, total: 0)) })
            return Self(
                pairs: 0, preferredOff: 0, preferredOn: 0, neither: 0,
                rejectedOff: 0, rejectedOn: 0, checksOff: zero, checksOn: zero
            )
        }
    }

    struct RejectedTakeRecord: Codable, Equatable, Sendable {
        let takeID: String
        let arm: Arm
        let reason: String
    }

    struct TallyReport: Codable, Equatable, Sendable {
        let version: Int
        let kind: Kind
        let referenceOrder: [String]
        let pairsPlanned: Int
        let pairsChosen: Int
        let complete: Bool
        let trained: GroupTally
        let heldOut: GroupTally
        let rejectedTakes: [RejectedTakeRecord]
        let limits: String
    }

    struct RevealedPair: Equatable, Identifiable, Sendable {
        var id: Int {
            pair
        }

        let pair: Int
        let transferID: String
        let customer: String
        let wearer: String?
        let thing: String
        let pose: String
        let seed: Int
        let isHeldOut: Bool
        let leftCode: String
        let leftArm: Arm
        let rightCode: String
        let rightArm: Arm
    }

    /// Imports a rendered still or clip under a fresh unique opaque path so filenames never disclose
    /// treatments and earlier saved outputs survive a failed `exam-state.json` write.
    mutating func importOutput(
        forCode code: String,
        from sourceURL: URL,
        in projectFolder: URL,
        recordedAt: Date = Date()
    ) async throws {
        guard revealedAt == nil else {
            throw StudioError.message("Outputs cannot be changed after the fitting exam has been revealed.")
        }
        guard let location = takeLocation(forCode: code) else {
            throw StudioError.message("Unknown blind code “\(code)”.")
        }
        let resolved = sourceURL.resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: resolved.path) else {
            throw StudioError.message("The selected output file could not be found.")
        }
        try await validateReadableMedia(at: resolved)
        let outputsDir = try storageDirectory(in: projectFolder).appendingPathComponent("outputs", isDirectory: true)
        try FileManager.default.createDirectory(at: outputsDir, withIntermediateDirectories: true)
        let rawExt = resolved.pathExtension.lowercased()
        let ext = rawExt.isEmpty || !rawExt.allSatisfy(\.isASCII) ? "png" : rawExt
        let destination = outputsDir.appendingPathComponent("\(code)-\(UUID().uuidString.lowercased()).\(ext)")
        try AtomicFile.write(Data(contentsOf: resolved), to: destination)
        let relative = try ComputeJobRequest.relative(destination, within: projectFolder)
        let digest = try RunArtifacts.sha256(of: destination)
        let wholeSecond = Date(timeIntervalSince1970: recordedAt.timeIntervalSince1970.rounded(.towardZero))
        transfers[location.transferIndex].takes[location.takeIndex].recordedOutput = RecordedOutput(
            relativePath: relative, sha256: digest, recordedAt: wholeSecond
        )
        // Updating evidence for a pair clears any prior draft choice for that pair before reveal.
        pairChoices.removeAll { $0.left == code || $0.right == code }
    }

    mutating func recordChoice(left: String, right: String, chosen: String?) throws {
        guard revealedAt == nil else {
            throw StudioError.message("Blind choices are locked after the exam has been revealed.")
        }
        guard let leftLoc = takeLocation(forCode: left), let rightLoc = takeLocation(forCode: right) else {
            throw StudioError.message("Blind choice references a code not on this exam's sheet.")
        }
        let leftTake = transfers[leftLoc.transferIndex].takes[leftLoc.takeIndex]
        let rightTake = transfers[rightLoc.transferIndex].takes[rightLoc.takeIndex]
        guard leftTake.transferID == rightTake.transferID,
              leftTake.seed == rightTake.seed,
              leftTake.arm != rightTake.arm else {
            throw StudioError.message("Codes \(left) and \(right) were not shown together as a matched pair.")
        }
        if let chosen, chosen != left, chosen != right {
            throw StudioError.message("Chosen code “\(chosen)” is not one of the two takes in its pair.")
        }
        pairChoices.removeAll {
            ($0.left == left && $0.right == right) || ($0.left == right && $0.right == left)
        }
        pairChoices.append(PairChoice(left: left, right: right, chosen: chosen))
    }

    mutating func recordAssessment(_ assessment: TakeAssessment) throws {
        guard revealedAt == nil else {
            throw StudioError.message("Take assessments are locked after the exam has been revealed.")
        }
        guard takeLocation(forCode: assessment.code) != nil else {
            throw StudioError.message("Assessment references unknown blind code “\(assessment.code)”.")
        }
        assessments.removeAll { $0.code == assessment.code }
        assessments.append(assessment)
    }

    /// Computes separate `trained` and `held_out` tallies matching `pod/scripts/fitting_exam.py`.
    /// When `requireComplete` is true, refuses incomplete pair coverage or missing/changed outputs on disk.
    func tally(in projectFolder: URL, requireComplete: Bool = true) throws -> TallyReport {
        try verifyAllPairChoices(in: projectFolder, requireAllOutputs: requireComplete)
        var trained = GroupTally.empty
        var heldOut = GroupTally.empty
        let chosenCount = try tallyChoices(trained: &trained, heldOut: &heldOut)
        let rejectedRecords = try tallyAssessments(trained: &trained, heldOut: &heldOut)
        let complete = chosenCount == blindPairs.count && allOutputsVerified(in: projectFolder)
        if requireComplete, !complete {
            throw StudioError.message(
                "Incomplete fitting comparison report (\(chosenCount)/\(blindPairs.count) pairs chosen). "
                    + "Record and verify every control output and blind choice before finalizing."
            )
        }
        return TallyReport(
            version: Self.currentVersion,
            kind: kind,
            referenceOrder: referenceOrder,
            pairsPlanned: blindPairs.count,
            pairsChosen: chosenCount,
            complete: complete,
            trained: trained,
            heldOut: heldOut,
            rejectedTakes: rejectedRecords,
            limits: Self.limitsNotice
        )
    }

    private func tallyChoices(trained: inout GroupTally, heldOut: inout GroupTally) throws -> Int {
        var seenPairs: Set<String> = []
        for choice in pairChoices {
            guard let leftLoc = takeLocation(forCode: choice.left),
                  let rightLoc = takeLocation(forCode: choice.right) else {
                throw StudioError.message("Choice references unknown blind code.")
            }
            let leftTransfer = transfers[leftLoc.transferIndex]
            let leftTake = leftTransfer.takes[leftLoc.takeIndex]
            let rightTake = transfers[rightLoc.transferIndex].takes[rightLoc.takeIndex]
            guard leftTake.transferID == rightTake.transferID,
                  leftTake.seed == rightTake.seed,
                  leftTake.arm != rightTake.arm else {
                throw StudioError.message("Codes \(choice.left) and \(choice.right) were not shown together.")
            }
            let pairKey = "\(leftTake.transferID):\(leftTake.seed)"
            guard seenPairs.insert(pairKey).inserted else {
                throw StudioError.message("The pair \(choice.left)/\(choice.right) was chosen twice.")
            }
            var target = leftTransfer.isHeldOut ? heldOut : trained
            target.pairs += 1
            if let chosen = choice.chosen {
                guard chosen == choice.left || chosen == choice.right else {
                    throw StudioError.message("Chosen code “\(chosen)” does not belong to pair.")
                }
                let winnerArm = chosen == choice.left ? leftTake.arm : rightTake.arm
                if winnerArm == .on { target.preferredOn += 1 } else { target.preferredOff += 1 }
            } else {
                target.neither += 1
            }
            if leftTransfer.isHeldOut { heldOut = target } else { trained = target }
        }
        return seenPairs.count
    }

    private func tallyAssessments(
        trained: inout GroupTally,
        heldOut: inout GroupTally
    ) throws -> [RejectedTakeRecord] {
        var assessedTakes: Set<String> = []
        var rejectedRecords: [RejectedTakeRecord] = []
        for assessment in assessments {
            guard let loc = takeLocation(forCode: assessment.code) else {
                throw StudioError.message("Assessment references unknown code “\(assessment.code)”.")
            }
            let transfer = transfers[loc.transferIndex]
            let take = transfer.takes[loc.takeIndex]
            guard assessedTakes.insert(take.id).inserted else {
                throw StudioError.message("Take \(assessment.code) was assessed twice.")
            }
            var group = transfer.isHeldOut ? heldOut : trained
            if let reason = assessment.rejectedReason?.trimmingCharacters(in: .whitespacesAndNewlines),
               !reason.isEmpty {
                if take.arm == .on { group.rejectedOn += 1 } else { group.rejectedOff += 1 }
                rejectedRecords.append(RejectedTakeRecord(takeID: take.id, arm: take.arm, reason: reason))
            }
            if assessment.hasTarget, transfer.judgingTarget != nil {
                for (check, passed) in assessment.checks {
                    if take.arm == .on {
                        var current = group.checksOn[check] ?? CheckTally(passed: 0, total: 0)
                        current.passed += passed ? 1 : 0
                        current.total += 1
                        group.checksOn[check] = current
                    } else {
                        var current = group.checksOff[check] ?? CheckTally(passed: 0, total: 0)
                        current.passed += passed ? 1 : 0
                        current.total += 1
                        group.checksOff[check] = current
                    }
                }
            }
            if transfer.isHeldOut { heldOut = group } else { trained = group }
        }
        return rejectedRecords
    }

    mutating func reveal(in projectFolder: URL) throws -> (pairs: [RevealedPair], report: TallyReport) {
        let report = try tally(in: projectFolder, requireComplete: true)
        if revealedAt == nil {
            revealedAt = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.towardZero))
        }
        return try (revealedPairs(), report)
    }

    func revealedPairs() throws -> [RevealedPair] {
        guard revealedAt != nil else {
            throw StudioError.message("Complete blind choices and reveal the fitting exam first.")
        }
        return try blindPairs.map { pair in
            guard let leftLoc = takeLocation(forCode: pair.left),
                  let rightLoc = takeLocation(forCode: pair.right) else {
                throw StudioError.message("Saved blind pair references a missing take.")
            }
            let transfer = transfers[leftLoc.transferIndex]
            let leftTake = transfer.takes[leftLoc.takeIndex]
            let rightTake = transfers[rightLoc.transferIndex].takes[rightLoc.takeIndex]
            return RevealedPair(
                pair: pair.pair,
                transferID: transfer.id,
                customer: transfer.customer,
                wearer: transfer.wearer,
                thing: transfer.thing,
                pose: transfer.pose,
                seed: leftTake.seed,
                isHeldOut: transfer.isHeldOut,
                leftCode: pair.left,
                leftArm: leftTake.arm,
                rightCode: pair.right,
                rightArm: rightTake.arm
            )
        }
    }

    func allOutputsVerified(in projectFolder: URL) -> Bool {
        transfers.allSatisfy { transfer in
            transfer.takes.allSatisfy { take in
                guard let output = take.recordedOutput,
                      let url = ReferenceAssetPaths.confinedURL(
                          relativePath: output.relativePath, in: projectFolder, requireExisting: true
                      ) else { return false }
                return (try? RunArtifacts.sha256(of: url)) == output.sha256
            }
        }
    }

    // MARK: - `pod/scripts/fitting_exam.py` JSON wire compatibility

    func exportExamJSON() -> Data {
        let payload = Self.canonicalExamJSONObject(kind: kind, seeds: seeds, transfers: transfers)
        return JSONValue.object(payload).pythonDumpsData(indent: 2)
    }

    func exportKeyJSON() -> Data {
        var codeMap: JSONObject = [:]
        for transfer in transfers {
            for take in transfer.takes {
                codeMap[take.blindCode] = .string(take.id)
            }
        }
        return JSONValue.object([
            "version": .int(Self.currentVersion),
            "exam": .string(examDigest),
            "codes": .object(codeMap),
        ]).pythonDumpsData(indent: 2)
    }

    func exportChoicesJSON() -> Data {
        let pairRows: [JSONValue] = pairChoices.map { choice in
            .object([
                "left": .string(choice.left),
                "right": .string(choice.right),
                "chosen": choice.chosen.map(JSONValue.string) ?? .null,
            ])
        }
        let takeRows: [JSONValue] = assessments.map { item in
            var obj: JSONObject = [
                "code": .string(item.code),
                "has_target": .bool(item.hasTarget),
            ]
            if let reason = item.rejectedReason, !reason.isEmpty {
                obj["rejected"] = .string(reason)
            }
            if !item.checks.isEmpty {
                var checksObj: JSONObject = [:]
                for check in Check.allCases {
                    if let passed = item.checks[check] {
                        checksObj[check.rawValue] = .bool(passed)
                    }
                }
                obj["checks"] = .object(checksObj)
            }
            return .object(obj)
        }
        return JSONValue.object([
            "pairs": .array(pairRows),
            "takes": .array(takeRows),
        ]).pythonDumpsData(indent: 2)
    }

    static func canonicalExamJSONObject(kind: Kind, seeds: [Int], transfers: [Transfer]) -> JSONObject {
        let transferJSON: [JSONValue] = transfers.map { transfer in
            var obj: JSONObject = [
                "id": .string(transfer.id),
                "customer": .string(transfer.customer),
            ]
            if let wearer = transfer.wearer {
                obj["wearer"] = .string(wearer)
            }
            obj["thing"] = .string(transfer.thing)
            obj["pose"] = .string(transfer.pose)
            obj["held_out"] = .bool(transfer.isHeldOut)
            obj["takes"] = .array(transfer.takes.map { take in
                .object([
                    "id": .string(take.id),
                    "seed": .int(take.seed),
                    "adapter": .string(take.arm.rawValue),
                ])
            })
            return .object(obj)
        }
        var swaps: [JSONValue] = []
        if kind == .outfit {
            for (change, hold) in [("wearer", "customer"), ("customer", "wearer")] {
                for first in 0 ..< transfers.count {
                    for second in (first + 1) ..< transfers.count {
                        let lhs = transfers[first]
                        let rhs = transfers[second]
                        let holdSame = hold == "customer" ? lhs.customer == rhs.customer : lhs.wearer == rhs.wearer
                        let changeDiff = change == "wearer" ? lhs.wearer != rhs.wearer : lhs.customer != rhs.customer
                        if holdSame, lhs.thing == rhs.thing, lhs.pose == rhs.pose, changeDiff {
                            swaps.append(.object([
                                "changes": .string(change),
                                "transfers": .array([.string(lhs.id), .string(rhs.id)]),
                            ]))
                        }
                    }
                }
            }
        }
        return [
            "version": .int(currentVersion),
            "kind": .string(kind.rawValue),
            "reference_order": .array(kind.referenceOrder.map(JSONValue.string)),
            "seeds": .array(seeds.map(JSONValue.int)),
            "transfers": .array(transferJSON),
            "swaps": .array(swaps),
        ]
    }

    func takeLocation(forCode code: String) -> (transferIndex: Int, takeIndex: Int)? {
        for (transferIndex, transfer) in transfers.enumerated() {
            if let takeIndex = transfer.takes.firstIndex(where: { $0.blindCode == code }) {
                return (transferIndex, takeIndex)
            }
        }
        return nil
    }

    private func verifyAllPairChoices(in projectFolder: URL, requireAllOutputs: Bool) throws {
        guard requireAllOutputs else { return }
        for transfer in transfers {
            for take in transfer.takes {
                guard let recorded = take.recordedOutput,
                      let url = ReferenceAssetPaths.confinedURL(
                          relativePath: recorded.relativePath, in: projectFolder, requireExisting: true
                      ),
                      (try? RunArtifacts.sha256(of: url)) == recorded.sha256 else {
                    throw StudioError.message(
                        "Output for blind code \(take.blindCode) is missing or changed on disk."
                    )
                }
            }
        }
    }

    private func validateReadableMedia(at url: URL) async throws {
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) >= 1 {
            return
        }
        do {
            let media = try await TakeMedia.measure(url)
            guard media.frameCount > 0, media.width > 0, media.height > 0 else {
                throw StudioError.message("Attached output must be a readable still image or video clip.")
            }
        } catch let error as StudioError {
            throw error
        } catch {
            throw StudioError.message("Attached output must be a readable still image or video clip.")
        }
    }
}

extension JSONValue {
    /// Deterministic compact JSON with sorted object keys (matching Python's `json.dumps(..., sort_keys=True,
    /// separators=(",", ":"))` used by `fitting_exam._exam_id`).
    func compactSortedJSON() -> String {
        switch self {
        case .null: return "null"
        case let .bool(flag): return flag ? "true" : "false"
        case let .int(number): return String(number)
        case let .double(number): return JSONValue.double(number).pythonDumps()
        case let .string(text): return JSONValue.string(text).pythonDumps()
        case let .array(items):
            return "[" + items.map { $0.compactSortedJSON() }.joined(separator: ",") + "]"
        case let .object(object):
            let sorted = object.pairs.sorted { $0.key < $1.key }
            let body = sorted.map { pair in
                JSONValue.string(pair.key).pythonDumps() + ":" + pair.value.compactSortedJSON()
            }.joined(separator: ",")
            return "{" + body + "}"
        }
    }
}

extension FittingExam {
    static func assignBlindCodes(
        transfers: [Transfer],
        examDigest: String,
        blindSeed: UInt64
    ) -> ([BlindPair], [Transfer]) {
        var rng = SeededSplitMix64(state: blindSeed ^ fnv1a64(examDigest))
        let prefix = String(
            SHA256.hash(data: Data("\(examDigest):\(blindSeed)".utf8))
                .map { String(format: "%02x", $0) }.joined().prefix(12)
        )
        var pairRefs: [(transferIndex: Int, seed: Int)] = []
        for (index, transfer) in transfers.enumerated() {
            let uniqueSeeds = Array(Set(transfer.takes.map(\.seed))).sorted()
            for seed in uniqueSeeds {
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
            let leftCode = codes.removeLast()
            let rightCode = codes.removeLast()
            let leftTake = updated[ref.transferIndex].takes[indices[0]]
            let rightTake = updated[ref.transferIndex].takes[indices[1]]
            updated[ref.transferIndex].takes[indices[0]] = PlannedTake(
                id: leftTake.id, transferID: leftTake.transferID, seed: leftTake.seed,
                arm: leftTake.arm, blindCode: leftCode,
                ref2vaRequest: leftTake.ref2vaRequest, recordedOutput: leftTake.recordedOutput
            )
            updated[ref.transferIndex].takes[indices[1]] = PlannedTake(
                id: rightTake.id, transferID: rightTake.transferID, seed: rightTake.seed,
                arm: rightTake.arm, blindCode: rightCode,
                ref2vaRequest: rightTake.ref2vaRequest, recordedOutput: rightTake.recordedOutput
            )
            blinds.append(BlindPair(
                pair: offset + 1,
                left: leftCode,
                right: rightCode,
                judgingTargetPath: updated[ref.transferIndex].judgingTarget?.relativePath
            ))
        }
        return (blinds, updated)
    }

    private static func fnv1a64(_ text: String) -> UInt64 {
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
