import ConceptCore
import Foundation
import PrevisCore

/// Private blind A/B comparison of two existing saved movie takes of one shot.
/// Conceals take numbers, recipes, seeds, chosen status, timings and costs behind opaque
/// `Clip A` / `Clip B` slots until a human verdict (usability, preference, and separate
/// picture/motion/identity/sound checks) is recorded and explicitly revealed.
struct BlindTakeReview: Codable, Equatable, Identifiable, Sendable {
    enum Slot: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
        case a = "A"
        case b = "B"

        var label: String {
            "Clip \(rawValue)"
        }

        var opposite: Self {
            self == .a ? .b : .a
        }
    }

    enum Usability: String, Codable, CaseIterable, Equatable, Sendable {
        case both = "Both"
        case onlyA = "Only A"
        case onlyB = "Only B"
        case neither = "Neither"

        func isUsable(_ slot: Slot) -> Bool {
            switch (self, slot) {
            case (.both, _), (.onlyA, .a), (.onlyB, .b): true
            default: false
            }
        }
    }

    enum Preference: String, Codable, CaseIterable, Equatable, Sendable {
        case a = "Clip A"
        case b = "Clip B"
        case tie = "Tie"
        case neither = "Neither"
    }

    enum Criterion: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
        case picture
        case motion
        case identity
        case sound

        var title: String {
            switch self {
            case .picture: "Picture"
            case .motion: "Motion"
            case .identity: "Identity"
            case .sound: "Sound"
            }
        }
    }

    enum CriterionJudgment: String, Codable, CaseIterable, Equatable, Sendable {
        case a = "A"
        case b = "B"
        case tie = "Tie"
        case neither = "Neither"
        case notApplicable = "N/A"
    }

    struct Verdict: Codable, Equatable, Sendable {
        var usability: Usability
        var preference: Preference
        var criteria: [Criterion: CriterionJudgment]
        var notes: String
        var recordedAt: Date

        init(
            usability: Usability,
            preference: Preference,
            criteria: [Criterion: CriterionJudgment],
            notes: String = "",
            recordedAt: Date = Date()
        ) {
            self.usability = usability
            self.preference = preference
            self.criteria = criteria
            self.notes = notes
            self.recordedAt = recordedAt
        }
    }

    /// Blind slot view containing only opaque identifiers and labels (no take identity or metadata).
    struct BlindSlot: Equatable, Identifiable, Sendable {
        let slot: Slot
        let reelID: UUID

        var id: UUID {
            reelID
        }

        var label: String {
            slot.label
        }
    }

    /// Concealed presentation projection safe to pass to UI before reveal.
    struct BlindPresentation: Equatable, Sendable {
        let reviewID: UUID
        let sceneID: String
        let shotID: String
        let slots: [BlindSlot]
        let hasVerdict: Bool
        let isRevealed: Bool

        func slot(for reelID: UUID?) -> Slot? {
            guard let reelID else { return nil }
            return slots.first { $0.reelID == reelID }?.slot
        }

        func label(for reelID: UUID?) -> String {
            slot(for: reelID)?.label ?? "Clip"
        }
    }

    struct RevealedTakeSummary: Equatable, Identifiable, Sendable {
        let slot: Slot
        let takeID: UUID
        let takeTitle: String
        let runLabel: String?
        let isChosen: Bool
        let modelTitle: String
        let recipe: String
        let frameSummary: String
        let seed: Int
        let routeSummary: String?
        let elapsedText: String
        let delayText: String?
        let executionText: String?
        let workerTimingText: String?
        let costText: String
        let costBasis: String

        var id: Slot {
            slot
        }
    }

    struct RevealedComparison: Equatable, Sendable {
        let reviewID: UUID
        let verdict: Verdict
        let revealedAt: Date
        let a: RevealedTakeSummary
        let b: RevealedTakeSummary

        func summary(for slot: Slot) -> RevealedTakeSummary {
            slot == .a ? a : b
        }

        var preferredTakeSummary: String {
            switch verdict.preference {
            case .a: "\(a.slot.label) (\(a.takeTitle))"
            case .b: "\(b.slot.label) (\(b.takeTitle))"
            case .tie: "Tie"
            case .neither: "Neither"
            }
        }

        var usableTakeSummary: String {
            switch verdict.usability {
            case .both: "Both (\(a.takeTitle) & \(b.takeTitle))"
            case .onlyA: "\(a.slot.label) (\(a.takeTitle))"
            case .onlyB: "\(b.slot.label) (\(b.takeTitle))"
            case .neither: "Neither"
            }
        }
    }

    static let currentVersion = 1

    var version = BlindTakeReview.currentVersion
    let id: UUID
    let sceneID: String
    let shotID: String
    let createdAt: Date
    /// Opaque reel IDs used on `TakeReviewClock` so take UUIDs never leak into player state before reveal.
    let slotAReelID: UUID
    let slotBReelID: UUID
    let slotATakeID: UUID
    let slotBTakeID: UUID
    let slotAMovieDigest: String
    let slotBMovieDigest: String
    var verdict: Verdict?
    var revealedAt: Date?

    var isRevealed: Bool {
        verdict != nil && revealedAt != nil
    }

    static func create(
        sceneID: String,
        shotID: String,
        first: TakeRecord,
        second: TakeRecord,
        swapped: Bool = Bool.random(),
        createdAt: Date = Date()
    ) throws -> Self {
        guard first.shotID == shotID, second.shotID == shotID else {
            throw StudioError.message("Blind A/B comparison requires two takes from the same shot.")
        }
        guard first.takeID != second.takeID else {
            throw StudioError.message("Choose two different takes of this shot to compare blind.")
        }
        guard let firstOutput = first.completedMovie, let secondOutput = second.completedMovie else {
            throw StudioError.message("Both takes must have saved playable movies before comparing blind.")
        }
        let slotA = swapped ? second : first
        let slotB = swapped ? first : second
        let outputA = swapped ? secondOutput : firstOutput
        let outputB = swapped ? firstOutput : secondOutput
        return Self(
            id: UUID(),
            sceneID: sceneID,
            shotID: shotID,
            createdAt: Self.wholeSecond(createdAt),
            slotAReelID: UUID(),
            slotBReelID: UUID(),
            slotATakeID: slotA.takeID,
            slotBTakeID: slotB.takeID,
            slotAMovieDigest: outputA.digest,
            slotBMovieDigest: outputB.digest
        )
    }

    func matchesPair(_ first: UUID, _ second: UUID) -> Bool {
        (slotATakeID == first && slotBTakeID == second) || (slotATakeID == second && slotBTakeID == first)
    }

    func takeID(for slot: Slot) -> UUID {
        slot == .a ? slotATakeID : slotBTakeID
    }

    func reelID(for slot: Slot) -> UUID {
        slot == .a ? slotAReelID : slotBReelID
    }

    func slot(for reelID: UUID?) -> Slot? {
        guard let reelID else { return nil }
        if reelID == slotAReelID { return .a }
        if reelID == slotBReelID { return .b }
        return nil
    }

    func presentation() -> BlindPresentation {
        BlindPresentation(
            reviewID: id,
            sceneID: sceneID,
            shotID: shotID,
            slots: [
                BlindSlot(slot: .a, reelID: slotAReelID),
                BlindSlot(slot: .b, reelID: slotBReelID),
            ],
            hasVerdict: verdict != nil,
            isRevealed: isRevealed
        )
    }

    mutating func recordVerdict(_ candidate: Verdict) throws {
        guard revealedAt == nil else {
            throw StudioError.message("The blind verdict is locked after settings and timings have been revealed.")
        }
        for criterion in Criterion.allCases where candidate.criteria[criterion] == nil {
            throw StudioError.message("Judge picture, motion, identity and sound separately before saving.")
        }
        var normalized = candidate
        normalized.notes = candidate.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        normalized.recordedAt = Self.wholeSecond(candidate.recordedAt)
        verdict = normalized
    }

    /// Reveals settings, timings and costs only after a verdict has been recorded.
    /// Stamps `revealedAt` on first reveal, locking the blind verdict permanently.
    mutating func reveal(
        takes: [TakeRecord],
        chosenTakeID: UUID? = nil,
        revealedAt: Date = Date()
    ) throws -> RevealedComparison {
        guard verdict != nil else {
            throw StudioError.message("Record your blind verdict before revealing settings and timings.")
        }
        if self.revealedAt == nil {
            self.revealedAt = Self.wholeSecond(revealedAt)
        }
        return try revealedComparison(takes: takes, chosenTakeID: chosenTakeID)
    }

    /// Read-only access to revealed details; refused unless a verdict was recorded and revealed.
    func revealedComparison(takes: [TakeRecord], chosenTakeID: UUID? = nil) throws -> RevealedComparison {
        guard let verdict, let revealedAt else {
            throw StudioError.message("Record your blind verdict and reveal before inspecting take details.")
        }
        let summaryA = try Self.summarize(slot: .a, takeID: slotATakeID, takes: takes, chosenTakeID: chosenTakeID)
        let summaryB = try Self.summarize(slot: .b, takeID: slotBTakeID, takes: takes, chosenTakeID: chosenTakeID)
        return RevealedComparison(
            reviewID: id,
            verdict: verdict,
            revealedAt: revealedAt,
            a: summaryA,
            b: summaryB
        )
    }

    private static func wholeSecond(_ date: Date) -> Date {
        Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.towardZero))
    }

    private static func summarize(
        slot: Slot,
        takeID: UUID,
        takes: [TakeRecord],
        chosenTakeID: UUID?
    ) throws -> RevealedTakeSummary {
        guard let index = takes.firstIndex(where: { $0.takeID == takeID }) else {
            throw StudioError.message("One of the compared takes is no longer available in this shot.")
        }
        let take = takes[index]
        let runLabel = formatRunLabel(name: take.runName, number: take.runNumber)
        let frameSummary = formatFrameSummary(take)
        let routeSummary = formatRouteSummary(take)
        let elapsedText = formatElapsed(take)
        let delayText = take.cost.serverlessDelayMS.map(formatMilliseconds)
        let executionText = formatExecution(take)
        let workerTimingText = take.execution.workerTiming.map(formatWorkerTiming)
        let costText = formatCost(take.cost)
        return RevealedTakeSummary(
            slot: slot,
            takeID: take.takeID,
            takeTitle: "Take \(index + 1)",
            runLabel: runLabel,
            isChosen: chosenTakeID == take.takeID,
            modelTitle: (take.request.renderModel ?? .h3).title,
            recipe: take.displayRecipe,
            frameSummary: frameSummary,
            seed: take.request.seed,
            routeSummary: routeSummary,
            elapsedText: elapsedText,
            delayText: delayText,
            executionText: executionText,
            workerTimingText: workerTimingText,
            costText: costText,
            costBasis: take.cost.basis
        )
    }

    private static func formatRunLabel(name: String?, number: Int?) -> String? {
        let parts = [
            name.flatMap { $0.isEmpty ? nil : $0 },
            number.map { "#\($0)" },
        ].compactMap(\.self)
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static func formatFrameSummary(_ take: TakeRecord) -> String {
        let frames = take.completedMovie?.media?.frameCount ?? take.request.expectedFrameCount
        if let media = take.completedMovie?.media {
            return "\(media.width) × \(media.height) · \(frames) frames at \(take.request.fps) fps"
        }
        return "\(frames) frames at \(take.request.fps) fps"
    }

    private static func formatRouteSummary(_ take: TakeRecord) -> String? {
        var parts: [String] = []
        if take.execution.renderEndpoint != nil {
            parts.append("Serverless")
        } else if take.execution.podID != nil || take.execution.server != nil {
            parts.append("Pod")
        }
        if let hardware = take.execution.hardware, !hardware.isEmpty {
            parts.append(hardware)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static func formatElapsed(_ take: TakeRecord) -> String {
        guard let start = take.execution.submittedAt, let end = take.execution.deliveredAt, end >= start else {
            return "Unmeasured"
        }
        return formatSeconds(end.timeIntervalSince(start))
    }

    private static func formatExecution(_ take: TakeRecord) -> String? {
        if let ms = take.cost.serverlessExecutionMS {
            return formatMilliseconds(ms)
        }
        if let start = take.execution.remoteStartedAt, let end = take.execution.remoteFinishedAt, end >= start {
            return formatSeconds(end.timeIntervalSince(start))
        }
        return nil
    }

    private static func formatWorkerTiming(_ timing: ServerlessMovie.Timing) -> String {
        "stage \(formatSeconds(timing.stage)) · render \(formatSeconds(timing.render)) "
            + "· stream \(formatSeconds(timing.stream))"
    }

    private static func formatCost(_ cost: TakeCost) -> String {
        let currency = cost.currency
        switch (cost.gpuCost, cost.encoderCost) {
        case let (gpu?, encoder?) where encoder > 0:
            let total = (gpu + encoder).formatted(.currency(code: currency))
            let gpuText = gpu.formatted(.currency(code: currency))
            let encText = encoder.formatted(.currency(code: currency))
            return "\(total) (render \(gpuText) + encode \(encText))"
        case let (gpu?, _):
            return gpu.formatted(.currency(code: currency))
        case let (nil, encoder?) where encoder > 0:
            return "Unmeasured (encode \(encoder.formatted(.currency(code: currency))))"
        default:
            return "Unmeasured"
        }
    }

    private static func formatMilliseconds(_ ms: Int) -> String {
        formatSeconds(Double(ms) / 1000)
    }

    private static func formatSeconds(_ seconds: Double) -> String {
        String(format: "%.2f s", seconds)
    }
}

private struct BlindTakeReviewStore: Codable {
    static let currentVersion = 1
    var version = BlindTakeReviewStore.currentVersion
    var reviews: [BlindTakeReview]
}

extension ProductionProject {
    func blindReviewsURL(sceneID: String, shotID: String) throws -> URL {
        guard !sceneID.contains("/"), !shotID.contains("/"),
              scenes.contains(where: { $0.id == sceneID && $0.shots.contains(where: { $0.id == shotID }) }),
              let url = ReferenceAssetPaths.confinedURL(
                  relativePath: "scenes/\(sceneID)/shots/\(shotID)/blind-reviews.json",
                  in: directory,
                  requireExisting: false
              )
        else {
            throw StudioError.message("Choose a shot inside this production.")
        }
        return url
    }

    func blindReviews(sceneID: String, shotID: String) throws -> [BlindTakeReview] {
        try requireNotBroken(sceneID)
        let url = try blindReviewsURL(sceneID: sceneID, shotID: shotID)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let store = try decoder.decode(BlindTakeReviewStore.self, from: Data(contentsOf: url))
        guard store.version == BlindTakeReviewStore.currentVersion else {
            throw StudioError.message("The saved blind reviews need a newer ConceptStudio.")
        }
        guard store.reviews.allSatisfy({
            $0.version == BlindTakeReview.currentVersion && $0.sceneID == sceneID && $0.shotID == shotID
        }) else {
            throw StudioError.message("A saved blind review does not match this shot.")
        }
        return store.reviews
    }

    func saveBlindReview(_ review: BlindTakeReview) throws {
        try requireWritableScene(review.sceneID)
        let url = try blindReviewsURL(sceneID: review.sceneID, shotID: review.shotID)
        var existing = try blindReviews(sceneID: review.sceneID, shotID: review.shotID)
        if let index = existing.firstIndex(where: { $0.id == review.id }) {
            existing[index] = review
        } else {
            existing.append(review)
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let payload = try encoder.encode(BlindTakeReviewStore(reviews: existing))
        try AtomicFile.write(payload, to: url)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// Loads the two blind-assigned takes onto opaque reel IDs for `TakeReviewClock`.
    @MainActor
    func blindReviewReels(for review: BlindTakeReview, takes: [TakeRecord]) throws -> [TakeReviewClock.Reel] {
        try BlindTakeReview.Slot.allCases.map { slot in
            let takeID = review.takeID(for: slot)
            guard let take = takes.first(where: { $0.takeID == takeID && $0.shotID == review.shotID }),
                  let output = take.completedMovie,
                  let media = output.media,
                  let timing = TakeReviewTiming(media: media)
            else {
                throw StudioError.message("\(slot.label) does not have a readable saved movie on disk.")
            }
            let url = try reviewMovieURL(output, sceneID: review.sceneID, shotID: review.shotID, takeID: takeID)
            return TakeReviewClock.Reel(
                id: review.reelID(for: slot),
                url: url,
                timing: timing,
                audioTracks: media.audioTracks
            )
        }
    }
}
