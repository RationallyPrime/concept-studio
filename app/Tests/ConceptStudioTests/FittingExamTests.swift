import ConceptCore
@testable import ConceptStudio
import CoreGraphics
import Foundation
import ImageIO
import ShotsMedia
import Synchronization
import Testing
import UniformTypeIdentifiers

@Suite("Fitting exam end-to-end and blind tally (F51 · KRA-1594)", .serialized)
@MainActor struct FittingExamTests {
    struct Fixture {
        let project: URL
        let run: TrainingRun
        let checkpoint: String
        let checkpointDigest: String
        let actorID: UUID
    }

    struct RenderPodEnv {
        let session: StudioSession
        let backend: FittingExamRentalWire
        let cleanup: () -> Void
    }

    @Test func emptyStatePlansQuotesAndRendersMatchedPairThroughManagedH3Pod() async throws {
        let fixture = try Self.makeFixture(role: .outfit)
        defer { try? FileManager.default.removeItem(at: fixture.project) }
        let env = try await Self.makeSessionWithRenderPod(project: fixture.project)
        defer { env.cleanup() }

        let model = FittingExamModel(
            session: env.session, run: fixture.run,
            checkpointPath: fixture.checkpoint, projectFolder: fixture.project
        )
        model.load()
        #expect(model.exams.isEmpty)
        #expect(model.kind == .outfit)
        #expect(model.trainingEvidence?.seenPeople.contains("aria") == true)
        #expect(model.trainingEvidence?.seenThings.contains("red coat") == true)

        let ext = fixture.project.appendingPathComponent("exam-photos", isDirectory: true)
        let unseenPerson = ext.appendingPathComponent("bram.png")
        let unseenOutfit = ext.appendingPathComponent("linen-suit.png")
        let unseenTarget = ext.appendingPathComponent("bram-dressed.png")
        try Self.writePNG(red: 111, green: 12, blue: 13, to: unseenPerson)
        try Self.writePNG(red: 14, green: 115, blue: 16, to: unseenOutfit)
        try Self.writePNG(red: 17, green: 18, blue: 119, to: unseenTarget)

        model.seedText = "42"
        model.frames = 5
        model.drafts[0].customer = "Ásta"
        model.drafts[0].wearer = "Sóra"
        model.drafts[0].thing = "Kápa"
        model.drafts[0].pose = "standandi á hlið"
        model.drafts[0].personPhoto = unseenPerson
        model.drafts[0].referencePhoto = unseenOutfit
        model.drafts[0].targetPhoto = unseenTarget
        model.drafts[0].prompt = "FIT7 <Subject 1> wears the outfit in <Picture 2>."

        let planned = try #require(model.freezeExam(blindSeed: 9))
        let pair = try #require(planned.blindPairs.first)

        // Scoring or choosing before media exists is refused.
        model.recordChoice(pair: pair, chosen: pair.left)
        #expect(model.errorMessage?.contains("Attach or render both outputs") == true)
        model.setCheck(code: pair.left, check: .shoulders, passed: true)
        #expect(model.errorMessage?.contains("Attach or render output") == true)

        model.openPairReview(pair: pair.pair)
        let review = try #require(model.activeReview)
        #expect(review.pendingTakeCount == 2 && review.targetExcludedFromModel && review.quote != nil)
        #expect(review.orderedRoles == ["character", "outfit"])
        #expect(review.offRequestSummary.contains(ShotPlan.referenceCheckpoint))
        #expect(review.onRequestSummary.contains(fixture.checkpoint))

        let outOff = ext.appendingPathComponent("rendered-off.png")
        let outOn = ext.appendingPathComponent("rendered-on.png")
        try Self.writePNG(red: 200, green: 30, blue: 40, to: outOff)
        try Self.writePNG(red: 30, green: 210, blue: 40, to: outOn)
        let mock = try FittingExamMockComfy(
            expectedLoRA: "conceptstudio/\(fixture.checkpointDigest).safetensors",
            outputFiles: [Data(contentsOf: outOff), Data(contentsOf: outOn)]
        )
        let urlSession = mock.makeSession()
        defer { urlSession.invalidateAndCancel() }

        await model.queueReviewedPair(review, urlSession: urlSession, pollInterval: .milliseconds(1))
        #expect(model.errorMessage == nil)
        #expect(mock.state.withLock { $0.uploadedImages.count } == 2)
        let takeInputs = await env.backend.requests.filter { $0.url?.path == "/take-input" }
        #expect(takeInputs.count == 1)

        let graphs = mock.state.withLock { $0.submittedGraphs }
        #expect(graphs.count == 2)
        let leftArm = try #require(planned.take(forCode: pair.left)?.arm)
        let rightArm = try #require(planned.take(forCode: pair.right)?.arm)
        let expectedLoRA = "conceptstudio/\(fixture.checkpointDigest).safetensors"
        for (graph, arm) in zip(graphs, [leftArm, rightArm]) {
            let val = H3CockpitGraph.value(at: CockpitLoRAValues.rows, in: graph)
            let rows = val?.arrayValue ?? val?.objectValue?["__value__"]?.arrayValue ?? []
            if arm == .off {
                #expect(rows.isEmpty)
            } else {
                #expect(rows.first?.objectValue?["name"]?.stringValue == expectedLoRA)
            }
        }
        let job = try #require(env.session.compute.jobs.records.last)
        #expect(!job.detail.contains(pair.left) && !job.detail.contains(pair.right))
        #expect(!job.detail.lowercased().contains("off") && !job.detail.lowercased().contains("on"))
        #expect(await !env.backend.watchdogApprovals.isEmpty)
        let targetHash = try RunArtifacts.sha256(of: unseenTarget)
        #expect(graphs.allSatisfy { !JSONValue.object($0).pythonDumps().contains(targetHash) })

        try Self.scoreRevealAndVerifyParity(env: env, fixture: fixture, pair: pair)
    }

    @Test func retainsPartialProgressAcrossInterruptedRenderAndSkipsCompletedTakeOnRetry() async throws {
        let fixture = try Self.makeFixture(role: .outfit)
        defer { try? FileManager.default.removeItem(at: fixture.project) }
        let env = try await Self.makeSessionWithRenderPod(project: fixture.project)
        defer { env.cleanup() }

        let ext = fixture.project.appendingPathComponent("partial-photos", isDirectory: true)
        let person = ext.appendingPathComponent("cora.png")
        let outfit = ext.appendingPathComponent("velvet-cape.png")
        let outOff = ext.appendingPathComponent("off.png")
        let outOn = ext.appendingPathComponent("on.png")
        try Self.writePNG(red: 21, green: 22, blue: 23, to: person)
        try Self.writePNG(red: 24, green: 25, blue: 26, to: outfit)
        try Self.writePNG(red: 210, green: 10, blue: 10, to: outOff)
        try Self.writePNG(red: 10, green: 210, blue: 10, to: outOn)

        let exam = try FittingExam.plan(FittingExam.PlanSpec(
            run: fixture.run, checkpointPath: fixture.checkpoint, kind: .outfit, seeds: [7], frames: 5,
            cases: [FittingExam.CaseSpec(
                customer: "Cora", wearer: "Ivo", thing: "Velvet Cape", pose: "turn",
                isHeldOut: true, personPhoto: person, referencePhoto: outfit,
                targetPhoto: nil, prompt: "FIT7 <Subject 1> wears the outfit in <Picture 2>."
            )],
            projectFolder: fixture.project
        ))
        try exam.save(in: fixture.project)

        let failingMock = try FittingExamMockComfy(
            expectedLoRA: "conceptstudio/\(fixture.checkpointDigest).safetensors",
            outputFiles: [Data(contentsOf: outOff)], failOnSubmitIndex: 1
        )
        let session1 = failingMock.makeSession()
        defer { session1.invalidateAndCancel() }
        let model = FittingExamModel(
            session: env.session, run: fixture.run,
            checkpointPath: fixture.checkpoint, projectFolder: fixture.project
        )
        model.load()
        model.openPairReview(pair: 1)
        let firstReview = try #require(model.activeReview)
        await model.queueReviewedPair(firstReview, urlSession: session1, pollInterval: .milliseconds(1))
        #expect(model.errorMessage != nil)

        let reloaded = FittingExamModel(
            session: env.session, run: fixture.run,
            checkpointPath: fixture.checkpoint, projectFolder: fixture.project
        )
        reloaded.load()
        reloaded.openPairReview(pair: 1)
        let retryReview = try #require(reloaded.activeReview)
        #expect(retryReview.pendingTakeCount == 1)

        let retryMock = try FittingExamMockComfy(
            expectedLoRA: "conceptstudio/\(fixture.checkpointDigest).safetensors",
            outputFiles: [Data(contentsOf: outOn)]
        )
        let session2 = retryMock.makeSession()
        defer { session2.invalidateAndCancel() }
        await reloaded.queueReviewedPair(retryReview, urlSession: session2, pollInterval: .milliseconds(1))
        #expect(reloaded.errorMessage == nil && retryMock.state.withLock { $0.submittedGraphs.count } == 1)
        #expect(reloaded.evidenceStatus.isComplete)
    }

    @Test func rejectsIdenticalPairOutputsAsInconclusiveAndInvalidatesDecisionsOnReplacement() async throws {
        let fixture = try Self.makeFixture(role: .outfit)
        defer { try? FileManager.default.removeItem(at: fixture.project) }
        let ext = fixture.project.appendingPathComponent("inconclusive", isDirectory: true)
        let person = ext.appendingPathComponent("kian.png"), outfit = ext.appendingPathComponent("wool-blazer.png")
        let target = ext.appendingPathComponent("kian-dressed.png"), imgA = ext.appendingPathComponent("a.png")
        let imgB = ext.appendingPathComponent("b.png"), imgC = ext.appendingPathComponent("c.png")
        try Self.writePNG(red: 31, green: 32, blue: 33, to: person)
        try Self.writePNG(red: 34, green: 35, blue: 36, to: outfit)
        try Self.writePNG(red: 37, green: 38, blue: 39, to: target)
        try Self.writePNG(red: 150, green: 50, blue: 50, to: imgA)
        try Self.writePNG(red: 50, green: 150, blue: 50, to: imgB)
        try Self.writePNG(red: 50, green: 50, blue: 150, to: imgC)

        var exam = try FittingExam.plan(FittingExam.PlanSpec(
            run: fixture.run, checkpointPath: fixture.checkpoint, kind: .outfit, seeds: [11], frames: 5,
            cases: [FittingExam.CaseSpec(
                customer: "Kian", wearer: "Tessa", thing: "Wool Blazer", pose: "front",
                isHeldOut: true, personPhoto: person, referencePhoto: outfit,
                targetPhoto: target, prompt: "FIT7 <Subject 1> wears the outfit in <Picture 2>."
            )],
            projectFolder: fixture.project
        ))
        let pair = try #require(exam.blindPairs.first)

        try await exam.importOutput(forCode: pair.left, from: imgA, in: fixture.project)
        try await exam.importOutput(forCode: pair.right, from: imgA, in: fixture.project)
        #expect(exam.pairHasIdenticalOutputs(pair, in: fixture.project))
        #expect(!exam.evidenceStatus(in: fixture.project).isComplete)
        #expect(throws: StudioError.self) {
            try exam.recordChoice(left: pair.left, right: pair.right, chosen: pair.left, in: fixture.project)
        }
        try exam.recordChoice(left: pair.left, right: pair.right, chosen: nil, in: fixture.project)
        #expect(throws: StudioError.self) { try exam.reveal(in: fixture.project) }

        try await exam.importOutput(forCode: pair.right, from: imgB, in: fixture.project)
        #expect(exam.pairChoices.isEmpty)
        try exam.recordChoice(left: pair.left, right: pair.right, chosen: pair.left, in: fixture.project)
        try exam.recordAssessment(
            FittingExam.TakeAssessment(
                code: pair.left,
                rejectedReason: nil,
                hasTarget: true,
                checks: [.identity: true]
            ),
            in: fixture.project
        )
        let priorLeftRel = try #require(exam.take(forCode: pair.left)?.recordedOutput?.relativePath)
        try await exam.importOutput(forCode: pair.left, from: imgC, in: fixture.project)
        #expect(FileManager.default.fileExists(atPath: fixture.project.appendingPathComponent(priorLeftRel).path))
        #expect(exam.pairChoices.isEmpty && exam.assessments.isEmpty)
    }

    @Test func requiresTrainingEvidenceAndConstrainsRoleToFittingDataset() throws {
        let noEvidence = try Self.makeFixture(role: .outfit, includeTrainingSet: false)
        defer { try? FileManager.default.removeItem(at: noEvidence.project) }
        let p1 = noEvidence.project.appendingPathComponent("new-person.png")
        let r1 = noEvidence.project.appendingPathComponent("new-outfit.png")
        try Self.writePNG(red: 101, green: 102, blue: 103, to: p1)
        try Self.writePNG(red: 104, green: 105, blue: 106, to: r1)
        #expect(throws: StudioError.self) {
            _ = try FittingExam.plan(FittingExam.PlanSpec(
                run: noEvidence.run, checkpointPath: noEvidence.checkpoint, kind: .outfit, seeds: [1], frames: 5,
                cases: [FittingExam.CaseSpec(
                    customer: "Mina", wearer: "Leo", thing: "Silk Vest", pose: "front",
                    isHeldOut: true, personPhoto: p1, referencePhoto: r1,
                    targetPhoto: nil, prompt: "FIT7 <Subject 1> wears the outfit in <Picture 2>."
                )],
                projectFolder: noEvidence.project
            ))
        }

        let outfitFixture = try Self.makeFixture(role: .outfit)
        defer { try? FileManager.default.removeItem(at: outfitFixture.project) }
        let p2 = outfitFixture.project.appendingPathComponent("unseen-p.png")
        let r2 = outfitFixture.project.appendingPathComponent("unseen-r.png")
        try Self.writePNG(red: 201, green: 202, blue: 203, to: p2)
        try Self.writePNG(red: 204, green: 205, blue: 206, to: r2)
        #expect(throws: StudioError.self) {
            _ = try FittingExam.plan(FittingExam.PlanSpec(
                run: outfitFixture.run, checkpointPath: outfitFixture.checkpoint, kind: .object, seeds: [1], frames: 5,
                cases: [FittingExam.CaseSpec(
                    customer: "Mina", wearer: nil, thing: "Brass Key", pose: "hold",
                    isHeldOut: true, personPhoto: p2, referencePhoto: r2,
                    targetPhoto: nil, prompt: "FIT7. <Subject 1> holds <Subject 2>."
                )],
                projectFolder: outfitFixture.project
            ))
        }

        let itemFixture = try Self.makeFixture(role: .item)
        defer { try? FileManager.default.removeItem(at: itemFixture.project) }
        let p3 = itemFixture.project.appendingPathComponent("prop-p.png")
        let r3 = itemFixture.project.appendingPathComponent("prop-r.png")
        try Self.writePNG(red: 61, green: 62, blue: 63, to: p3)
        try Self.writePNG(red: 64, green: 65, blue: 66, to: r3)
        let itemExam = try FittingExam.plan(FittingExam.PlanSpec(
            run: itemFixture.run, checkpointPath: itemFixture.checkpoint, kind: .object, seeds: [1], frames: 5,
            cases: [FittingExam.CaseSpec(
                customer: "Mina", wearer: nil, thing: "Brass Compass", pose: "hold",
                isHeldOut: true, personPhoto: p3, referencePhoto: r3,
                targetPhoto: nil, prompt: "FIT7. <Subject 1> holds <Subject 2>."
            )],
            projectFolder: itemFixture.project
        ))
        #expect(itemExam.kind == .object && itemExam.referenceOrder == ["customer", "object"])
    }

    @Test func guardsSeenIdentitiesAndOutfitsBeyondImageHashes() throws {
        let fixture = try Self.makeFixture(role: .outfit)
        defer { try? FileManager.default.removeItem(at: fixture.project) }
        let p2 = fixture.project.appendingPathComponent("unseen-p.png")
        let r2 = fixture.project.appendingPathComponent("unseen-r.png")
        try Self.writePNG(red: 201, green: 202, blue: 203, to: p2)
        try Self.writePNG(red: 204, green: 205, blue: 206, to: r2)
        func expectRejected(customer: String, thing: String, personAssetID: UUID? = nil) {
            #expect(throws: StudioError.self) {
                _ = try FittingExam.plan(FittingExam.PlanSpec(
                    run: fixture.run, checkpointPath: fixture.checkpoint, kind: .outfit, seeds: [1], frames: 5,
                    cases: [FittingExam.CaseSpec(
                        customer: customer, wearer: "Leo", thing: thing, pose: "front",
                        isHeldOut: true, personPhoto: p2, referencePhoto: r2, targetPhoto: nil,
                        prompt: "FIT7 <Subject 1> wears the outfit in <Picture 2>.", personAssetID: personAssetID
                    )],
                    projectFolder: fixture.project
                ))
            }
        }
        expectRejected(customer: "  ARIA ", thing: "Silk Vest")
        expectRejected(customer: "Mina", thing: "red coat")
        expectRejected(customer: "Alias Name", thing: "Silk Vest", personAssetID: fixture.actorID)
    }

    @Test func reopensEarlierFittingRunExamsAfterNewerFittingRunCompletes() throws {
        let fixture = try Self.makeFixture(role: .outfit)
        defer { try? FileManager.default.removeItem(at: fixture.project) }
        let p = fixture.project.appendingPathComponent("earlier-p.png")
        let r = fixture.project.appendingPathComponent("earlier-r.png")
        try Self.writePNG(red: 81, green: 82, blue: 83, to: p)
        try Self.writePNG(red: 84, green: 85, blue: 86, to: r)
        let saved = try FittingExam.plan(FittingExam.PlanSpec(
            run: fixture.run, checkpointPath: fixture.checkpoint, kind: .outfit, seeds: [5], frames: 5,
            cases: [FittingExam.CaseSpec(
                customer: "Ásta", wearer: "Bram", thing: "Kápa", pose: "front",
                isHeldOut: true, personPhoto: p, referencePhoto: r,
                targetPhoto: nil, prompt: "FIT7 <Subject 1> wears the outfit in <Picture 2>."
            )],
            projectFolder: fixture.project
        ))
        try saved.save(in: fixture.project)

        let newer = TrainingRun(
            runID: "run-fit-002", trainer: fixture.run.trainer, datasetRepo: "", datasetContainsVideo: false,
            localInputDigest: fixture.run.localInputDigest, paramsJSON: fixture.run.paramsJSON,
            volumeID: fixture.run.volumeID, startedAt: fixture.run.startedAt, updatedAt: fixture.run.updatedAt,
            checkpoints: fixture.run.checkpoints, localFolder: fixture.run.localFolder,
            retrievedCheckpoint: fixture.run.retrievedCheckpoint, podSpendAtStart: 0
        )
        let targetsDefault = FittingTrainingView.examTargets(
            runs: [fixture.run, newer], selectedRunID: "", savedExams: [saved]
        )
        #expect(targetsDefault.map(\.run.runID) == ["run-fit-002", "run-fit-001"])
        let targetsSelectedEarlier = FittingTrainingView.examTargets(
            runs: [fixture.run, newer], selectedRunID: "run-fit-001", savedExams: [saved]
        )
        #expect(targetsSelectedEarlier.map(\.run.runID) == ["run-fit-001", "run-fit-002"])
    }
}

@MainActor
extension FittingExamTests {
    static func writePNG(red: UInt8, green: UInt8, blue: UInt8, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var pixel: [UInt8] = [red, green, blue, 255]
        let ctx = try #require(CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let image = try #require(ctx.makeImage())
        let dest = try #require(CGImageDestinationCreateWithURL(
            url as CFURL, UTType.png.identifier as CFString, 1, nil
        ))
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))
    }

    static func makeFixture(
        role: ReferenceAssetRole = .outfit,
        includeTrainingSet: Bool = true
    ) throws -> Fixture {
        let project = temporaryTestDirectory("fitting-exam-f51")
        let photos = project.appendingPathComponent("fixture-photos", isDirectory: true)
        let trainPerson = photos.appendingPathComponent("train-aria.png")
        let trainRef = photos.appendingPathComponent("train-coat.png")
        let trainTarget = photos.appendingPathComponent("train-target.png")
        try writePNG(red: 10, green: 20, blue: 30, to: trainPerson)
        try writePNG(red: 40, green: 50, blue: 60, to: trainRef)
        try writePNG(red: 70, green: 80, blue: 90, to: trainTarget)

        let actorID = UUID()
        var fittingDigest: String?
        if includeTrainingSet {
            let actor = ProductionAsset(assetID: actorID, slug: "aria", name: "Aria", role: .character, description: "")
            let refAsset = ProductionAsset(
                assetID: UUID(), slug: role == .item ? "lantern" : "red-coat",
                name: role == .item ? "Lantern" : "Red Coat", role: role, description: ""
            )
            let example = FittingExample(
                person: .init(url: trainPerson, asset: actor),
                reference: .init(url: trainRef, asset: refAsset),
                target: trainTarget,
                detail: role == .item ? "<Subject 1> lifts <Subject 2>." : "Studio test."
            )
            fittingDigest = try FittingDataset.save([example], in: project, triggers: ["FIT7"], role: role).digest
        }

        let runID = "run-fit-001"
        let runFolder = project.appendingPathComponent("results/\(runID)", isDirectory: true)
        try FileManager.default.createDirectory(at: runFolder, withIntermediateDirectories: true)
        let checkpoint = "adapter_step_500.safetensors"
        let checkpointURL = runFolder.appendingPathComponent(checkpoint)
        try Data("synthetic-pruned-ref2va-fitting-weights".utf8).write(to: checkpointURL)
        let digest = try RunArtifacts.sha256(of: checkpointURL)

        let now = Date()
        let params: JSONObject = [
            "base_model": .string(GPUWorkspace.h3BaseModel),
            "trigger_words": .array([.string("FIT7")]),
            "extra": .object([
                "model": .object([
                    "arch": .string("minimax_h3_ref2va"),
                    "model_kwargs": .object(["partition": .string(FittingDataset.partition)]),
                ]),
            ]),
        ]
        let run = TrainingRun(
            runID: runID, trainer: "aitoolkit", datasetRepo: "", datasetContainsVideo: false,
            localInputDigest: fittingDigest, paramsJSON: JSONValue.object(params).pythonDumpsData(),
            volumeID: "vol-fit", startedAt: now, updatedAt: now,
            checkpoints: [RunFile(path: checkpoint, size: 39, sha256: digest)],
            localFolder: runFolder.path,
            retrievedCheckpoint: RunFile(path: checkpoint, size: 39, sha256: digest),
            podSpendAtStart: 0
        )
        var record = ProjectTrainingRecord.load(from: project)
        record.runs = [run]
        record.fittingDigest = fittingDigest
        try record.save(to: project)
        return Fixture(
            project: project, run: run, checkpoint: checkpoint, checkpointDigest: digest, actorID: actorID
        )
    }

    static func makeSessionWithRenderPod(project: URL) async throws -> RenderPodEnv {
        let (prefs, suite) = try temporaryPreferences()
        let session = makeTestSession(preferences: prefs)
        let backend = FittingExamRentalWire()
        let clock: @Sendable () -> Date = { Date() }
        let rental = CockpitPodRental(
            preferences: prefs, credentials: { "configured-key" }, transport: backend, clock: clock,
            guardStatus: { _, policy in
                CockpitPodGuardStatus(
                    podID: "exact123", startsAtMilliseconds: policy.startsAtMilliseconds,
                    observedAtMilliseconds: Int64(clock().timeIntervalSince1970 * 1000),
                    state: "armed", reason: nil, spentUSD: policy.minimumSpentUSD,
                    spendingLimitUSD: policy.spendingLimitUSD, hourlyRateUSD: policy.hourlyRateUSD,
                    idleMinutes: policy.idleMinutes, acceptsRefPackProbe: nil
                )
            },
            queuedWork: { _ in false },
            isReady: { $0.host() == "exact123-8188.proxy.runpod.net" }
        )
        session.compute.rental = rental
        session.compute.jobs.makeBookmark = { Data($0.path.utf8) }
        session.compute.jobs.resolveBookmark = { _ in project }
        session.compute.jobs.permitsDispatch = { id, external in id == "exact123" && external == nil }
        session.compute.jobs.ready = {}
        await rental.refreshOffers()
        try await rental.rent(rental.quote(#require(rental.inventory?.offers.first)))
        await backend.setPolicy(rental.receipt?.protection)
        return RenderPodEnv(
            session: session, backend: backend,
            cleanup: { prefs.removePersistentDomain(forName: suite) }
        )
    }

    static func scoreRevealAndVerifyParity(
        env: RenderPodEnv, fixture: Fixture, pair: FittingExam.BlindPair
    ) throws {
        let reopened = FittingExamModel(
            session: env.session, run: fixture.run,
            checkpointPath: fixture.checkpoint, projectFolder: fixture.project
        )
        reopened.load()
        let liveExam = try #require(reopened.selectedExam)
        let onCode = try #require(liveExam.transfers[0].takes.first(where: { $0.arm == .on })?.blindCode)
        let offCode = try #require(liveExam.transfers[0].takes.first(where: { $0.arm == .off })?.blindCode)
        reopened.recordChoice(pair: pair, chosen: onCode)
        reopened.setCheck(code: onCode, check: .shoulders, passed: true)
        reopened.setCheck(code: onCode, check: .identity, passed: true)
        reopened.setCheck(code: offCode, check: .shoulders, passed: false)
        reopened.setRejectedReason(code: offCode, reason: "collar collapsed")
        reopened.setCheck(code: onCode, check: .motion, passed: true)
        #expect(reopened.errorMessage?.contains("Stills cannot judge motion") == true)

        reopened.revealExam()
        let report = try #require(reopened.report)
        #expect(report.complete && report.heldOut.preferredOn == 1 && report.heldOut.rejectedOff == 1)
        #expect(report.heldOut.checksOn[.shoulders] == FittingExam.CheckTally(passed: 1, total: 1))
        #expect(report.heldOut.checksOff[.shoulders] == FittingExam.CheckTally(passed: 0, total: 1))
        #expect(report.trained.pairs == 0)

        let bundleDir = fixture.project.appendingPathComponent("python-parity", isDirectory: true)
        reopened.exportBundle(to: bundleDir)
        let script = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("pod/scripts/fitting_exam.py")
        guard FileManager.default.fileExists(atPath: script.path) else { return }
        let reportURL = bundleDir.appendingPathComponent("py-report.json")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [
            "python3", script.path, "tally",
            bundleDir.appendingPathComponent("exam.json").path,
            bundleDir.appendingPathComponent("key.json").path,
            bundleDir.appendingPathComponent("choices.json").path,
            reportURL.path,
        ]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        let py = try #require(try JSONValue(parsing: Data(contentsOf: reportURL)).objectValue)
        #expect(py["complete"] == .bool(report.complete))
        #expect(py["pairs_chosen"] == .int(report.pairsChosen))
        #expect(py["held_out"]?.objectValue?["preferred"]?.objectValue?["on"] == .int(report.heldOut.preferredOn))
        #expect(py["held_out"]?.objectValue?["rejected"]?.objectValue?["off"] == .int(report.heldOut.rejectedOff))
        #expect(py["limits"] == .string(report.limits))
    }
}
