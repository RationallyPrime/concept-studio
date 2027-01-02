import ConceptCore
import CryptoKit
import Foundation

extension FittingExam {
    struct ServerlessQuote: Codable, Equatable, Sendable {
        let price: ServerlessPost.Price
        let image: String
        let revision: String
        let destination: String?
        let privateDigests: Set<String>
    }

    /// Immutable approval snapshot bound to a `ComputeJobRequest.fittingExamPair` job.
    /// Locks the reviewed subset of blind take codes, frozen Ref2VA graph digests, checkpoint/reference
    /// digests, settings, and serverless quote so neither enqueue nor recovery can widen a one-take
    /// approval or re-POST an already collected take whose saved movie vanished.
    struct ApprovedPairRender: Codable, Equatable, Sendable {
        let examID: UUID
        let examDigest: String
        let pair: Int
        let approvedTakeCodes: [String]
        let seed: Int
        let frames: Int
        let checkpointPath: String
        let checkpointDigest: String
        let adapterStrength: Double
        let orderedRoles: [String]
        let orderedReferencePaths: [String]
        let personReferenceDigest: String
        let secondaryReferenceDigest: String
        let referenceSections: String
        let prompt: String
        let graphDigestsByCode: [String: String]
        // Older saved requests retain their original lease for collection only.
        var quote: ProductionOperationQuote?
        var serverless: ServerlessQuote?
    }

    /// Explicit, blind-preserving review of the matched off/on Ref2VA requests and GPU quote for one pair.
    /// Never discloses which blind code (`leftCode` vs `rightCode`) carries the adapter.
    struct PairRenderReview: Equatable, Identifiable, Sendable {
        var id: String {
            "\(examID.uuidString)-\(pair)"
        }

        let examID: UUID
        let examDigest: String
        let pair: Int
        let leftCode: String
        let rightCode: String
        let approvedTakeCodes: [String]
        let seed: Int
        let frames: Int
        let checkpointModel: String
        let checkpointPath: String
        let checkpointDigest: String
        let adapterStrength: Double
        let orderedRoles: [String]
        let orderedReferencePaths: [String]
        let personReferenceDigest: String
        let secondaryReferenceDigest: String
        let referenceSections: String
        let prompt: String
        let graphDigestsByCode: [String: String]
        let targetExcludedFromModel: Bool
        var quote: ServerlessQuote?
        let offRequestSummary: String
        let onRequestSummary: String

        var pendingTakeCount: Int {
            approvedTakeCodes.count
        }

        func approvedRender() -> ApprovedPairRender? {
            guard let quote, !approvedTakeCodes.isEmpty else { return nil }
            return ApprovedPairRender(
                examID: examID, examDigest: examDigest, pair: pair,
                approvedTakeCodes: approvedTakeCodes, seed: seed, frames: frames,
                checkpointPath: checkpointPath, checkpointDigest: checkpointDigest,
                adapterStrength: adapterStrength, orderedRoles: orderedRoles,
                orderedReferencePaths: orderedReferencePaths,
                personReferenceDigest: personReferenceDigest,
                secondaryReferenceDigest: secondaryReferenceDigest,
                referenceSections: referenceSections, prompt: prompt,
                graphDigestsByCode: graphDigestsByCode, serverless: quote
            )
        }

        func requireApprovedRender() throws -> ApprovedPairRender {
            guard quote != nil else {
                throw StudioError.message("Review the current serverless rate and transfers before queueing this pair.")
            }
            guard let approval = approvedRender() else {
                throw StudioError.message("Both outputs for pair #\(pair) are already saved.")
            }
            return approval
        }
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The seeds in a typed list: whole numbers from 0, with commas between them. Anything else is left out.
    static func seeds(in text: String) -> [Int] {
        text.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .filter { $0 >= 0 }
    }

    static func stateFileURL(examID: UUID, in projectFolder: URL) throws -> URL {
        try ReferenceAssetPaths.resultsURL(
            "\(folderName)/\(examID.uuidString)/exam-state.json", in: projectFolder,
            problem: "Invalid fitting exam path."
        )
    }

    /// Returns both takes of `pairNumber` strictly in blind presentation order (`[pair.left, pair.right]`),
    /// never sorted by `.off`/`.on`, so execution progress and partial interruptions cannot leak the blind key.
    func pairTakes(for pairNumber: Int) throws -> (transfer: Transfer, takes: [PlannedTake]) {
        guard let pair = blindPairs.first(where: { $0.pair == pairNumber }),
              let leftLoc = takeLocation(forCode: pair.left),
              let rightLoc = takeLocation(forCode: pair.right),
              leftLoc.transferIndex == rightLoc.transferIndex else {
            throw StudioError.message("Fitting exam pair #\(pairNumber) could not be found.")
        }
        let transfer = transfers[leftLoc.transferIndex]
        let ordered = [transfer.takes[leftLoc.takeIndex], transfer.takes[rightLoc.takeIndex]]
        guard Set(ordered.map(\.arm)) == [.off, .on] else {
            throw StudioError.message("Pair #\(pairNumber) does not have matched off and on Ref2VA takes.")
        }
        return (transfer, ordered)
    }

    func pairHasPendingSubmission(_ pair: BlindPair, in projectFolder: URL) -> Bool {
        [pair.left, pair.right].contains { code in
            guard !isOutputVerified(forCode: code, in: projectFolder),
                  let take = take(forCode: code) else { return false }
            return take.hasPendingSubmission
        }
    }

    func renderReview(
        for pairNumber: Int,
        in projectFolder: URL
    ) throws -> PairRenderReview {
        try verifyControlAlignment()
        guard let pair = blindPairs.first(where: { $0.pair == pairNumber }) else {
            throw StudioError.message("Fitting exam pair #\(pairNumber) could not be found.")
        }
        guard !pairHasPendingSubmission(pair, in: projectFolder) else {
            throw StudioError.message(
                "Pair #\(pairNumber) has a pending or uncertain GPU submission. Recover it in Compute first."
            )
        }
        let (transfer, takes) = try pairTakes(for: pairNumber)
        if takes.contains(where: {
            $0.recordedOutput != nil && !isOutputVerified(forCode: $0.blindCode, in: projectFolder)
        }) {
            throw StudioError.message(
                "A previously collected output for pair #\(pairNumber) is missing or changed on disk "
                    + "and will not be re-rendered automatically. Restore the saved file or attach a replacement."
            )
        }
        guard let off = takes.first(where: { $0.arm == .off }),
              let on = takes.first(where: { $0.arm == .on }) else {
            throw StudioError.message("Pair #\(pairNumber) does not have matched off and on Ref2VA takes.")
        }
        let pendingTakes = takes.filter { $0.recordedOutput == nil }
        let digests = Dictionary(
            uniqueKeysWithValues: pendingTakes.map { ($0.blindCode, Self.sha256Hex($0.ref2vaRequest.graphJSON)) }
        )
        let offSummary = "Ref2VA base (\(off.ref2vaRequest.checkpointModel)), node 155 LoRA off, "
            + "seed \(off.seed), \(off.ref2vaRequest.frames) frames, "
            + "picture_1=\(off.ref2vaRequest.orderedRoles.first ?? "character"), "
            + "picture_2=\(off.ref2vaRequest.orderedRoles.last ?? "outfit")."
        let onSummary = "Ref2VA + local fitting checkpoint (\(checkpointPath) @ "
            + "\(String(format: "%.2f", adapterStrength))), seed \(on.seed), \(on.ref2vaRequest.frames) frames, "
            + "identical references, prompt and schedule."
        return PairRenderReview(
            examID: id, examDigest: examDigest, pair: pairNumber,
            leftCode: pair.left, rightCode: pair.right,
            approvedTakeCodes: pendingTakes.map(\.blindCode),
            seed: off.seed, frames: off.ref2vaRequest.frames,
            checkpointModel: off.ref2vaRequest.checkpointModel,
            checkpointPath: checkpointPath, checkpointDigest: checkpointDigest,
            adapterStrength: adapterStrength,
            orderedRoles: off.ref2vaRequest.orderedRoles,
            orderedReferencePaths: off.ref2vaRequest.orderedReferencePaths,
            personReferenceDigest: transfer.personReference.sha256,
            secondaryReferenceDigest: transfer.secondaryReference.sha256,
            referenceSections: off.ref2vaRequest.referenceSections,
            prompt: off.ref2vaRequest.prompt, graphDigestsByCode: digests,
            targetExcludedFromModel: off.ref2vaRequest.targetExcludedFromModel
                && on.ref2vaRequest.targetExcludedFromModel,
            quote: nil, offRequestSummary: offSummary, onRequestSummary: onSummary
        )
    }

    /// Rechecks that the saved exam, frozen Ref2VA take graphs, references, settings, and already-collected
    /// outputs still match the exact `ApprovedPairRender` bound when the director approved this job.
    func verifyApprovedRender(
        _ approval: ApprovedPairRender,
        in projectFolder: URL,
        allowRecordedApprovedTakes: Bool,
        requireCollectedOutputsIntact: Bool = true
    ) throws -> (transfer: Transfer, approvedTakes: [PlannedTake]) {
        guard revealedAt == nil else {
            throw StudioError.message("This fitting exam is already revealed and locked.")
        }
        try verifyControlAlignment()
        guard id == approval.examID, examDigest == approval.examDigest,
              checkpointPath == approval.checkpointPath, checkpointDigest == approval.checkpointDigest,
              adapterStrength == approval.adapterStrength, frames == approval.frames else {
            throw StudioError.message(
                "The fitting exam checkpoint or settings changed after review. Review pair #\(approval.pair) again."
            )
        }
        let (transfer, takes) = try pairTakes(for: approval.pair)
        guard transfer.personReference.sha256 == approval.personReferenceDigest,
              transfer.secondaryReference.sha256 == approval.secondaryReferenceDigest else {
            throw StudioError.message(
                "The pair #\(approval.pair) reference photos changed after review. Review the pair again."
            )
        }
        let approvedTakes = try validatedApprovedTakes(
            approval, takes: takes, allowRecordedApprovedTakes: allowRecordedApprovedTakes
        )
        try verifyUnapprovedAndCollectedOutputs(
            approval, takes: takes, approvedTakes: approvedTakes,
            in: projectFolder, requireIntact: requireCollectedOutputsIntact
        )
        return (transfer, approvedTakes)
    }

    private func validatedApprovedTakes(
        _ approval: ApprovedPairRender,
        takes: [PlannedTake],
        allowRecordedApprovedTakes: Bool
    ) throws -> [PlannedTake] {
        let codes = approval.approvedTakeCodes
        guard !codes.isEmpty, Set(codes).count == codes.count else {
            throw StudioError.message("Approved fitting exam pair #\(approval.pair) has no valid takes to run.")
        }
        let approved = takes.filter { codes.contains($0.blindCode) }
        guard approved.map(\.blindCode) == codes else {
            throw StudioError.message("The approved take list for pair #\(approval.pair) no longer matches the exam.")
        }
        for take in approved {
            let req = take.ref2vaRequest
            guard take.seed == approval.seed, req.frames == approval.frames,
                  req.orderedRoles == approval.orderedRoles,
                  req.orderedReferencePaths == approval.orderedReferencePaths,
                  req.referenceSections == approval.referenceSections,
                  req.prompt == approval.prompt,
                  Self.sha256Hex(req.graphJSON) == approval.graphDigestsByCode[take.blindCode] else {
                throw StudioError.message(
                    "The approved Ref2VA request for pair #\(approval.pair) changed after review."
                )
            }
            if !allowRecordedApprovedTakes {
                guard take.recordedOutput == nil else {
                    throw StudioError.message(
                        "An approved take in pair #\(approval.pair) was already collected. Review the pair again."
                    )
                }
                guard !take.hasPendingSubmission else {
                    throw StudioError.message(
                        "Pair #\(approval.pair) already has a pending submission. Recover it in Compute."
                    )
                }
            }
        }
        return approved
    }

    private func verifyUnapprovedAndCollectedOutputs(
        _ approval: ApprovedPairRender,
        takes: [PlannedTake],
        approvedTakes: [PlannedTake],
        in projectFolder: URL,
        requireIntact: Bool
    ) throws {
        let missingMessage = "A previously collected output for pair #\(approval.pair) is missing or changed on disk "
            + "and will not be re-rendered automatically. Restore the saved file or attach a replacement."
        let approvedSet = Set(approvedTakes.map(\.blindCode))
        for take in takes where !approvedSet.contains(take.blindCode) {
            guard take.recordedOutput != nil else {
                throw StudioError.message(
                    "An unapproved take in pair #\(approval.pair) has no saved output. Review the pair again."
                )
            }
            if requireIntact, !isOutputVerified(forCode: take.blindCode, in: projectFolder) {
                throw StudioError.message(missingMessage)
            }
        }
        if requireIntact {
            for take in approvedTakes where take.recordedOutput != nil {
                guard isOutputVerified(forCode: take.blindCode, in: projectFolder) else {
                    throw StudioError.message(missingMessage)
                }
            }
        }
    }
}
