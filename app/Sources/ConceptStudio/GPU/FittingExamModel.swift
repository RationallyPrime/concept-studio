import ConceptCore
import Foundation
import Observation
import ShotsMedia

/// Drives the end-to-end blind fitting exam sheet from its empty starting state:
/// loading verified training evidence, planning exams (`FittingExam.plan`), reviewing/quoting
/// matched off/on Ref2VA requests on the existing H3 pod path, retaining partial progress,
/// recording separate blind criteria (`recordAssessment`), invalidating decisions on replacement,
/// and revealing/tallying complete distinct pairs.
@MainActor @Observable
final class FittingExamModel {
    struct CaseDraft: Identifiable {
        let id = UUID()
        var isHeldOut = true
        var customer = ""
        var wearer = ""
        var thing = ""
        var pose = "standing front"
        var personPhoto: URL?
        var referencePhoto: URL?
        var targetPhoto: URL?
        var prompt = ""
        var personAssetID: UUID?
        var referenceAssetID: UUID?
    }

    let session: StudioSession
    let run: TrainingRun
    let checkpointPath: String
    let projectFolder: URL

    var trainingEvidence: FittingExam.TrainingEvidence?
    var trainingEvidenceError: String?
    var kind: FittingExam.Kind = .outfit
    var extraSeenPeopleText = ""
    var extraSeenThingsText = ""
    var seedText = "42, 117"
    var frames = 5
    var adapterStrength = 1.0
    var drafts: [CaseDraft] = [CaseDraft()]

    var exams: [FittingExam] = []
    var selectedID: UUID?
    var evidenceStatus: LTXIdentityComparison.EvidenceStatus = .inconclusive(reasons: [])
    var report: FittingExam.TallyReport?
    var revealed: [FittingExam.RevealedPair]?
    var activeReview: FittingExam.PairRenderReview?
    var mutating = false
    var statusMessage: String?
    var errorMessage: String?

    init(session: StudioSession, run: TrainingRun, checkpointPath: String, projectFolder: URL) {
        self.session = session
        self.run = run
        self.checkpointPath = checkpointPath
        self.projectFolder = projectFolder
    }

    var selectedExam: FittingExam? {
        exams.first { $0.id == selectedID }
    }

    var parsedSeeds: [Int] {
        seedText.split(separator: ",")
            .compactMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .filter { $0 >= 0 }
    }

    var plannedBillableTakes: Int {
        drafts.count * Set(parsedSeeds).count * 2
    }

    var canPlan: Bool {
        !mutating && trainingEvidence != nil && !drafts.isEmpty && !parsedSeeds.isEmpty
    }

    func load() {
        errorMessage = nil
        reloadTrainingEvidence()
        reloadExams()
    }

    func reloadTrainingEvidence() {
        trainingEvidenceError = nil
        do {
            let evidence = try FittingExam.loadTrainingEvidence(
                for: run,
                in: projectFolder,
                extraSeenPeople: parseCSV(extraSeenPeopleText),
                extraSeenThings: parseCSV(extraSeenThingsText),
                productionAssets: session.production?.assets ?? [],
                productionDirectory: session.production?.directory
            )
            trainingEvidence = evidence
            if let role = evidence?.trainingRole, let derivedKind = FittingExam.Kind(trainingRole: role) {
                kind = derivedKind
            }
            if evidence == nil {
                trainingEvidenceError = "This run has no verified local FittingDataset digest. "
                    + "Held-out pairs cannot be planned without verified training evidence."
            }
        } catch {
            trainingEvidence = nil
            trainingEvidenceError = StudioSession.describe(error)
        }
    }

    func reloadExams() {
        do {
            exams = try FittingExam.loadAll(in: projectFolder).filter { $0.runID == run.runID }
            if selectedID == nil || !exams.contains(where: { $0.id == selectedID }) {
                selectedID = exams.last?.id
            }
            syncSelection()
        } catch {
            errorMessage = StudioSession.describe(error)
        }
    }

    func syncSelection() {
        guard let exam = selectedExam else {
            evidenceStatus = .inconclusive(reasons: [])
            report = nil
            revealed = nil
            return
        }
        evidenceStatus = exam.evidenceStatus(in: projectFolder)
        if exam.revealedAt != nil {
            revealed = try? exam.revealedPairs()
            report = try? exam.tally(in: projectFolder, requireComplete: false)
        } else {
            revealed = nil
            report = nil
        }
    }

    func addDraft() {
        drafts.append(CaseDraft())
    }

    func removeDraft(id: UUID) {
        guard drafts.count > 1 else { return }
        drafts.removeAll { $0.id == id }
    }

    @discardableResult
    func freezeExam(blindSeed: UInt64 = 1) -> FittingExam? {
        guard !mutating else { return nil }
        mutating = true
        errorMessage = nil
        statusMessage = nil
        defer { mutating = false }
        do {
            let cases: [FittingExam.CaseSpec] = try drafts.map { draft in
                guard let person = draft.personPhoto, let reference = draft.referencePhoto else {
                    throw StudioError.message("Choose both a person photo and an outfit/prop photo for every pair.")
                }
                return FittingExam.CaseSpec(
                    customer: draft.customer,
                    wearer: kind == .outfit ? draft.wearer : nil,
                    thing: draft.thing,
                    pose: draft.pose,
                    isHeldOut: draft.isHeldOut,
                    personPhoto: person,
                    referencePhoto: reference,
                    targetPhoto: draft.targetPhoto,
                    prompt: draft.prompt,
                    personAssetID: draft.personAssetID,
                    referenceAssetID: draft.referenceAssetID
                )
            }
            let quote = session.fittingExamQuote()
            let spec = FittingExam.PlanSpec(
                run: run,
                checkpointPath: checkpointPath,
                kind: kind,
                seeds: parsedSeeds,
                frames: frames,
                adapterStrength: adapterStrength,
                cases: cases,
                projectFolder: projectFolder,
                extraSeenPeople: parseCSV(extraSeenPeopleText),
                extraSeenThings: parseCSV(extraSeenThingsText),
                productionAssets: session.production?.assets ?? [],
                productionDirectory: session.production?.directory,
                blindSeed: blindSeed,
                hourlyRateUSD: quote?.hourlyRate
            )
            let planned = try FittingExam.plan(spec)
            try planned.save(in: projectFolder)
            reloadTrainingEvidence()
            reloadExams()
            selectedID = planned.id
            syncSelection()
            statusMessage = "Froze blind fitting exam (\(planned.billableTakeCount) Ref2VA control takes). "
                + "Nothing was submitted for rendering."
            return planned
        } catch {
            errorMessage = StudioSession.describe(error)
            return nil
        }
    }

    func openPairReview(pair: Int) {
        guard let exam = selectedExam else { return }
        errorMessage = nil
        do {
            activeReview = try session.fittingExamPairReview(exam, pair: pair, in: projectFolder)
        } catch {
            errorMessage = StudioSession.describe(error)
        }
    }

    func queueReviewedPair(
        _ review: FittingExam.PairRenderReview,
        urlSession: URLSession = .shared,
        pollInterval: Duration = .seconds(2)
    ) async {
        guard !mutating else { return }
        guard let quote = review.quote else {
            errorMessage = "Approve an H3 render pod in Compute before queueing matched Ref2VA takes."
            return
        }
        mutating = true
        errorMessage = nil
        statusMessage = nil
        defer { mutating = false }
        do {
            _ = try await session.queueFittingExamPair(
                examID: review.examID,
                pair: review.pair,
                in: projectFolder,
                quote: quote,
                session: urlSession,
                pollInterval: pollInterval
            )
            activeReview = nil
            reloadExams()
            selectedID = review.examID
            syncSelection()
            statusMessage = "Rendered and saved matched blind outputs for pair #\(review.pair)."
        } catch {
            reloadExams()
            errorMessage = StudioSession.describe(error)
        }
    }

    func attachOutput(forCode code: String, from file: URL) async {
        guard !mutating, let exam = selectedExam, exam.revealedAt == nil else { return }
        mutating = true
        errorMessage = nil
        statusMessage = nil
        let targetID = exam.id
        defer { mutating = false }
        do {
            let stateFile = try FittingExam.stateFileURL(examID: targetID, in: projectFolder)
            var updated = try FittingExam.load(from: stateFile)
            try await updated.importOutput(forCode: code, from: file, in: projectFolder)
            try updated.save(in: projectFolder)
            reloadExams()
            selectedID = targetID
            syncSelection()
            statusMessage = "Saved output for \(code). Any earlier blind choice or criteria on it was cleared."
        } catch {
            errorMessage = StudioSession.describe(error)
        }
    }

    func recordChoice(pair: FittingExam.BlindPair, chosen: String?) {
        guard !mutating, let exam = selectedExam, exam.revealedAt == nil else { return }
        mutating = true
        errorMessage = nil
        defer { mutating = false }
        do {
            let stateFile = try FittingExam.stateFileURL(examID: exam.id, in: projectFolder)
            var updated = try FittingExam.load(from: stateFile)
            try updated.recordChoice(left: pair.left, right: pair.right, chosen: chosen, in: projectFolder)
            try updated.save(in: projectFolder)
            reloadExams()
            selectedID = updated.id
            syncSelection()
        } catch {
            errorMessage = StudioSession.describe(error)
        }
    }

    func setCheck(code: String, check: FittingExam.Check, passed: Bool?) {
        guard let exam = selectedExam else { return }
        let existing = exam.assessments.first { $0.code == code }
        var checks = existing?.checks ?? [:]
        checks[check] = passed
        let hasTarget = exam.takeLocation(forCode: code).map { exam.transfers[$0.transferIndex].judgingTarget != nil }
            ?? false
        saveAssessment(FittingExam.TakeAssessment(
            code: code, rejectedReason: existing?.rejectedReason, hasTarget: hasTarget && !checks.isEmpty,
            checks: checks
        ))
    }

    func setRejectedReason(code: String, reason: String?) {
        guard let exam = selectedExam else { return }
        let existing = exam.assessments.first { $0.code == code }
        let checks = existing?.checks ?? [:]
        let hasTarget = exam.takeLocation(forCode: code).map { exam.transfers[$0.transferIndex].judgingTarget != nil }
            ?? false
        saveAssessment(FittingExam.TakeAssessment(
            code: code, rejectedReason: reason, hasTarget: hasTarget && !checks.isEmpty, checks: checks
        ))
    }

    func saveAssessment(_ assessment: FittingExam.TakeAssessment) {
        guard !mutating, let exam = selectedExam, exam.revealedAt == nil else { return }
        mutating = true
        errorMessage = nil
        defer { mutating = false }
        do {
            let stateFile = try FittingExam.stateFileURL(examID: exam.id, in: projectFolder)
            var updated = try FittingExam.load(from: stateFile)
            try updated.recordAssessment(assessment, in: projectFolder)
            try updated.save(in: projectFolder)
            reloadExams()
            selectedID = updated.id
            syncSelection()
        } catch {
            errorMessage = StudioSession.describe(error)
        }
    }

    func revealExam() {
        guard !mutating, let exam = selectedExam else { return }
        mutating = true
        errorMessage = nil
        defer { mutating = false }
        do {
            let stateFile = try FittingExam.stateFileURL(examID: exam.id, in: projectFolder)
            var updated = try FittingExam.load(from: stateFile)
            let result = try updated.reveal(in: projectFolder)
            try updated.save(in: projectFolder)
            reloadExams()
            selectedID = updated.id
            revealed = result.pairs
            report = result.report
            statusMessage = "Revealed and tallied blind fitting exam."
        } catch {
            errorMessage = StudioSession.describe(error)
        }
    }

    func exportBundle(to directory: URL) {
        guard let exam = selectedExam else { return }
        errorMessage = nil
        do {
            try exam.exportBundle(to: directory)
            statusMessage = "Exported fitting_exam.py bundle (exam.json, key.json, choices.json) "
                + "to \(directory.lastPathComponent)."
        } catch {
            errorMessage = StudioSession.describe(error)
        }
    }

    private func parseCSV(_ text: String) -> [String] {
        text.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}
