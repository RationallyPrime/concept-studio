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
        let inconclusivePairs: [Int]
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

    /// Confirms every matched off/on pair differs ONLY in node `155` (the LoRA slot) and `15.run_name`,
    /// preserves `[character, secondary]` picture order, and never carries the human-judging target.
    func verifyControlAlignment() throws {
        for transfer in transfers {
            for seed in seeds {
                guard let off = transfer.takes.first(where: { $0.seed == seed && $0.arm == .off }),
                      let on = transfer.takes.first(where: { $0.seed == seed && $0.arm == .on }) else {
                    throw StudioError.message("Transfer \(transfer.id) seed \(seed) is missing off or on control.")
                }
                let offGraph = try off.ref2vaRequest.decodedGraph()
                let onGraph = try on.ref2vaRequest.decodedGraph()
                guard try normalizedComparisonGraph(offGraph) == normalizedComparisonGraph(onGraph) else {
                    throw StudioError.message("Off and on Ref2VA graphs diverged outside the fitting adapter.")
                }
                guard H3CockpitGraph.value(at: .init(node: "41", input: "unet_name"), in: offGraph)
                    == .string(ShotPlan.referenceCheckpoint),
                    H3CockpitGraph.value(at: .init(node: "192", input: "picture_1"), in: offGraph)
                    == .array([.string("92"), .int(0)]),
                    H3CockpitGraph.value(at: .init(node: "192", input: "picture_2"), in: offGraph)
                    == .array([.string("94"), .int(0)]) else {
                    throw StudioError.message("Ref2VA graph must bind referenceCheckpoint with picture_1/picture_2.")
                }
                let offValue = H3CockpitGraph.value(at: CockpitLoRAValues.rows, in: offGraph)
                let onValue = H3CockpitGraph.value(at: CockpitLoRAValues.rows, in: onGraph)
                let offRows = offValue?.arrayValue ?? offValue?.objectValue?["__value__"]?.arrayValue ?? []
                let onRows = onValue?.arrayValue ?? onValue?.objectValue?["__value__"]?.arrayValue ?? []
                let offText = H3CockpitGraph.value(at: CockpitLoRAValues.text, in: offGraph)?.stringValue ?? ""
                let onText = H3CockpitGraph.value(at: CockpitLoRAValues.text, in: onGraph)?.stringValue ?? ""
                let expectedLoRA = "conceptstudio/\(checkpointDigest).safetensors"
                guard offRows.allSatisfy({ $0.objectValue?["active"]?.boolValue != true }),
                      offText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      onRows.contains(where: {
                          $0.objectValue?["active"]?.boolValue == true
                              && $0.objectValue?["name"]?.stringValue == expectedLoRA
                      }),
                      onText.contains(expectedLoRA) else {
                    throw StudioError.message("Off/on Ref2VA adapter wiring does not match the pinned checkpoint.")
                }
                if let target = transfer.judgingTarget {
                    for request in [off.ref2vaRequest, on.ref2vaRequest] {
                        let text = String(data: request.graphJSON, encoding: .utf8) ?? ""
                        guard request.targetExcludedFromModel,
                              !text.contains(target.sha256), !text.contains(target.relativePath) else {
                            throw StudioError.message("Target judging photo leaked into a Ref2VA render graph.")
                        }
                    }
                }
            }
        }
    }

    private func normalizedComparisonGraph(_ graph: JSONObject) throws -> JSONObject {
        var draft = H3CockpitGraph.Draft(graph)
        draft.set("15", "run_name", .string("normalized"))
        draft.set("155", "loras", .object(["__value__": .array([])]))
        draft.set("155", "text", .string(""))
        return draft.nodes
    }

    /// Reuses `#316`'s `EvidenceStatus` contract to verify every take on disk and reject byte-identical
    /// off/on pair outputs as inconclusive.
    func evidenceStatus(in projectFolder: URL) -> LTXIdentityComparison.EvidenceStatus {
        var reasons: [String] = []
        for pair in blindPairs {
            guard let left = take(forCode: pair.left), let right = take(forCode: pair.right) else {
                reasons.append("Pair \(pair.pair) references a missing blind take.")
                continue
            }
            let leftOK = isOutputVerified(left, in: projectFolder)
            let rightOK = isOutputVerified(right, in: projectFolder)
            if !leftOK { reasons.append("Output \(pair.left) (pair \(pair.pair)) is missing or changed on disk.") }
            if !rightOK { reasons.append("Output \(pair.right) (pair \(pair.pair)) is missing or changed on disk.") }
            if leftOK, rightOK, let lHash = left.recordedOutput?.sha256, lHash == right.recordedOutput?.sha256 {
                reasons.append(
                    "Pair \(pair.pair) (\(pair.left), \(pair.right)) has byte-identical outputs; "
                        + "identical pair outputs are inconclusive."
                )
            }
        }
        return reasons.isEmpty ? .complete : .inconclusive(reasons: reasons)
    }

    func pairHasVerifiedOutputs(_ pair: BlindPair, in projectFolder: URL) -> Bool {
        guard let left = take(forCode: pair.left), let right = take(forCode: pair.right) else { return false }
        return isOutputVerified(left, in: projectFolder) && isOutputVerified(right, in: projectFolder)
    }

    func pairHasIdenticalOutputs(_ pair: BlindPair, in projectFolder: URL) -> Bool {
        guard pairHasVerifiedOutputs(pair, in: projectFolder),
              let left = take(forCode: pair.left)?.recordedOutput,
              let right = take(forCode: pair.right)?.recordedOutput else { return false }
        return left.sha256 == right.sha256
    }

    func isOutputVerified(forCode code: String, in projectFolder: URL) -> Bool {
        guard let take = take(forCode: code) else { return false }
        return isOutputVerified(take, in: projectFolder)
    }

    private func isOutputVerified(_ take: PlannedTake, in projectFolder: URL) -> Bool {
        guard let output = take.recordedOutput,
              let url = ReferenceAssetPaths.confinedURL(
                  relativePath: output.relativePath, in: projectFolder, requireExisting: true
              ) else { return false }
        return (try? RunArtifacts.sha256(of: url)) == output.sha256
    }

    /// Imports a rendered still or clip under a fresh unique opaque path so filenames never disclose
    /// treatments, earlier saved outputs survive failed JSON saves, and prior choices and assessments
    /// on the replaced output are invalidated immediately.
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
        // Invalidate both pair winner choices and take assessments after output replacement.
        pairChoices.removeAll { $0.left == code || $0.right == code }
        assessments.removeAll { $0.code == code }
    }

    mutating func recordChoice(left: String, right: String, chosen: String?, in projectFolder: URL) throws {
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
        guard isOutputVerified(leftTake, in: projectFolder),
              isOutputVerified(rightTake, in: projectFolder) else {
            throw StudioError.message("Attach or render both outputs in this pair before choosing a preference.")
        }
        if let chosen {
            guard chosen == left || chosen == right else {
                throw StudioError.message("Chosen code “\(chosen)” is not one of the two takes in its pair.")
            }
            if leftTake.recordedOutput?.sha256 == rightTake.recordedOutput?.sha256 {
                throw StudioError.message(
                    "Both outputs in this pair are byte-identical (inconclusive). Replace an output or choose Neither."
                )
            }
        }
        pairChoices.removeAll {
            ($0.left == left && $0.right == right) || ($0.left == right && $0.right == left)
        }
        pairChoices.append(PairChoice(left: left, right: right, chosen: chosen))
    }

    mutating func recordAssessment(_ assessment: TakeAssessment, in projectFolder: URL) throws {
        guard revealedAt == nil else {
            throw StudioError.message("Take assessments are locked after the exam has been revealed.")
        }
        guard let location = takeLocation(forCode: assessment.code) else {
            throw StudioError.message("Assessment references unknown blind code “\(assessment.code)”.")
        }
        let transfer = transfers[location.transferIndex]
        let take = transfer.takes[location.takeIndex]
        guard isOutputVerified(take, in: projectFolder), let output = take.recordedOutput else {
            throw StudioError.message("Attach or render output \(assessment.code) before scoring its criteria.")
        }
        let hasRealTarget = transfer.judgingTarget != nil
        if assessment.hasTarget || !assessment.checks.isEmpty {
            guard hasRealTarget else {
                throw StudioError.message("Target comparison checks require a real dressed target photograph.")
            }
        }
        if assessment.checks[.motion] != nil,
           !Sources.isVideo(Sources.suffix(of: URL(fileURLWithPath: output.relativePath).lastPathComponent)) {
            throw StudioError.message("Stills cannot judge motion; leave Motion unscored for still outputs.")
        }
        let cleanedReason = assessment.rejectedReason?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = TakeAssessment(
            code: assessment.code,
            rejectedReason: cleanedReason?.isEmpty == true ? nil : cleanedReason,
            hasTarget: hasRealTarget && !assessment.checks.isEmpty,
            checks: hasRealTarget ? assessment.checks : [:]
        )
        assessments.removeAll { $0.code == assessment.code }
        if normalized.rejectedReason != nil || !normalized.checks.isEmpty {
            assessments.append(normalized)
        }
    }

    /// Computes separate `trained` and `held_out` tallies matching `pod/scripts/fitting_exam.py`.
    /// Rejects missing outputs, byte-identical pair outputs, or incomplete choices when `requireComplete` is true.
    func tally(in projectFolder: URL, requireComplete: Bool = true) throws -> TallyReport {
        let status = evidenceStatus(in: projectFolder)
        let identicalPairs = blindPairs.filter { pairHasIdenticalOutputs($0, in: projectFolder) }.map(\.pair)
        if requireComplete, !status.isComplete {
            throw StudioError.message("Inconclusive fitting exam: " + status.reasons.joined(separator: " "))
        }
        var trained = GroupTally.empty
        var heldOut = GroupTally.empty
        let chosenCount = try tallyChoices(
            trained: &trained, heldOut: &heldOut, identicalPairs: Set(identicalPairs)
        )
        let rejectedRecords = try tallyAssessments(trained: &trained, heldOut: &heldOut)
        let complete = status.isComplete && chosenCount == blindPairs.count && identicalPairs.isEmpty
        if requireComplete, !complete {
            throw StudioError.message(
                "Incomplete fitting comparison report (\(chosenCount)/\(blindPairs.count) pairs chosen). "
                    + "Record every blind choice on distinct verified outputs before revealing."
            )
        }
        return TallyReport(
            version: Self.currentVersion,
            kind: kind,
            referenceOrder: referenceOrder,
            pairsPlanned: blindPairs.count,
            pairsChosen: chosenCount,
            inconclusivePairs: identicalPairs,
            complete: complete,
            trained: trained,
            heldOut: heldOut,
            rejectedTakes: rejectedRecords,
            limits: Self.limitsNotice
        )
    }

    private func tallyChoices(
        trained: inout GroupTally,
        heldOut: inout GroupTally,
        identicalPairs: Set<Int>
    ) throws -> Int {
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
            if let pairNum = blindPairs.first(where: {
                ($0.left == choice.left && $0.right == choice.right)
                    || ($0.left == choice.right && $0.right == choice.left)
            })?.pair, identicalPairs.contains(pairNum) {
                continue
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
                pair: pair.pair, transferID: transfer.id,
                customer: transfer.customer, wearer: transfer.wearer,
                thing: transfer.thing, pose: transfer.pose,
                seed: leftTake.seed, isHeldOut: transfer.isHeldOut,
                leftCode: pair.left, leftArm: leftTake.arm,
                rightCode: pair.right, rightArm: rightTake.arm
            )
        }
    }

    // MARK: - `pod/scripts/fitting_exam.py` JSON wire compatibility

    func exportBundle(to directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try AtomicFile.write(exportExamJSON(), to: directory.appendingPathComponent("exam.json"))
        try AtomicFile.write(exportKeyJSON(), to: directory.appendingPathComponent("key.json"))
        try AtomicFile.write(exportChoicesJSON(), to: directory.appendingPathComponent("choices.json"))
    }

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
            "version": .int(1), "exam": .string(examDigest), "codes": .object(codeMap),
        ]).pythonDumpsData(indent: 2)
    }

    func exportChoicesJSON() -> Data {
        let pairRows: [JSONValue] = pairChoices.map { choice in
            .object([
                "left": .string(choice.left), "right": .string(choice.right),
                "chosen": choice.chosen.map(JSONValue.string) ?? .null,
            ])
        }
        let takeRows: [JSONValue] = assessments.map { item in
            var obj: JSONObject = ["code": .string(item.code), "has_target": .bool(item.hasTarget)]
            if let reason = item.rejectedReason, !reason.isEmpty { obj["rejected"] = .string(reason) }
            if !item.checks.isEmpty {
                var checksObj: JSONObject = [:]
                for check in Check.allCases {
                    if let passed = item.checks[check] { checksObj[check.rawValue] = .bool(passed) }
                }
                obj["checks"] = .object(checksObj)
            }
            return .object(obj)
        }
        return JSONValue.object(["pairs": .array(pairRows), "takes": .array(takeRows)]).pythonDumpsData(indent: 2)
    }

    static func canonicalExamJSONObject(kind: Kind, seeds: [Int], transfers: [Transfer]) -> JSONObject {
        let transferJSON: [JSONValue] = transfers.map { transfer in
            var obj: JSONObject = ["id": .string(transfer.id), "customer": .string(transfer.customer)]
            if let wearer = transfer.wearer { obj["wearer"] = .string(wearer) }
            obj["thing"] = .string(transfer.thing)
            obj["pose"] = .string(transfer.pose)
            obj["held_out"] = .bool(transfer.isHeldOut)
            obj["takes"] = .array(transfer.takes.map { take in
                .object(["id": .string(take.id), "seed": .int(take.seed), "adapter": .string(take.arm.rawValue)])
            })
            return .object(obj)
        }
        var swaps: [JSONValue] = []
        if kind == .outfit {
            for (change, hold) in [("wearer", "customer"), ("customer", "wearer")] {
                for first in 0 ..< transfers.count {
                    for second in (first + 1) ..< transfers.count {
                        let lhs = transfers[first], rhs = transfers[second]
                        let holdSame = hold == "customer" ? lhs.customer == rhs.customer : lhs.wearer == rhs.wearer
                        let changeDiff = change == "wearer" ? lhs.wearer != rhs.wearer : lhs.customer != rhs.customer
                        if holdSame, lhs.thing == rhs.thing, lhs.pose == rhs.pose, changeDiff {
                            swaps.append(.object([
                                "changes": .string(change), "transfers": .array([.string(lhs.id), .string(rhs.id)]),
                            ]))
                        }
                    }
                }
            }
        }
        return [
            "version": .int(1), "kind": .string(kind.rawValue),
            "reference_order": .array(kind.referenceOrder.map(JSONValue.string)),
            "seeds": .array(seeds.map(JSONValue.int)),
            "transfers": .array(transferJSON), "swaps": .array(swaps),
        ]
    }

    func take(forCode code: String) -> PlannedTake? {
        takeLocation(forCode: code).map { transfers[$0.transferIndex].takes[$0.takeIndex] }
    }

    func takeLocation(forCode code: String) -> (transferIndex: Int, takeIndex: Int)? {
        for (transferIndex, transfer) in transfers.enumerated() {
            if let takeIndex = transfer.takes.firstIndex(where: { $0.blindCode == code }) {
                return (transferIndex, takeIndex)
            }
        }
        return nil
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
    /// Deterministic compact JSON matching Python's `json.dumps(..., sort_keys=True, separators=(",", ":"))`
    /// with default `ensure_ascii=True`, so non-ASCII names (e.g. `Ásta`) hash identically to `fitting_exam._exam_id`.
    func compactSortedJSON() -> String {
        switch self {
        case .null: return "null"
        case let .bool(flag): return flag ? "true" : "false"
        case let .int(number): return String(number)
        case let .double(number): return JSONValue.double(number).pythonDumps()
        case let .string(text): return Self.pythonEnsureASCIIString(text)
        case let .array(items): return "[" + items.map { $0.compactSortedJSON() }.joined(separator: ",") + "]"
        case let .object(object):
            let sorted = object.pairs.sorted { $0.key < $1.key }
            let body = sorted.map { Self.pythonEnsureASCIIString($0.key) + ":" + $0.value.compactSortedJSON() }
                .joined(separator: ",")
            return "{" + body + "}"
        }
    }

    private static func pythonEnsureASCIIString(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x08: out += "\\b"
            case 0x0C: out += "\\f"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0x00 ..< 0x20:
                out += String(format: "\\u%04x", scalar.value)
            case 0x20 ..< 0x80:
                out.unicodeScalars.append(scalar)
            default:
                for unit in scalar.utf16 {
                    out += String(format: "\\u%04x", unit)
                }
            }
        }
        out += "\""
        return out
    }
}
