import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

@Suite("Fitting exam paid-path recovery and blind execution order (F51 · KRA-1594)", .serialized)
@MainActor struct FittingExamRecoveryTests {
    @Test func blindExecutionOrderFollowsRandomizedLeftRightAndNeverLeaksArmOrder() async throws {
        let fixture = try FittingExamTests.makeFixture(role: .outfit)
        defer { try? FileManager.default.removeItem(at: fixture.project) }
        let env = try await FittingExamTests.makeSessionWithRenderPod(project: fixture.project)
        defer { env.cleanup() }

        let ext = fixture.project.appendingPathComponent("order-photos", isDirectory: true)
        let person = ext.appendingPathComponent("person.png")
        let outfit = ext.appendingPathComponent("outfit.png")
        let out1 = ext.appendingPathComponent("out-1.png")
        let out2 = ext.appendingPathComponent("out-2.png")
        try FittingExamTests.writePNG(red: 12, green: 34, blue: 56, to: person)
        try FittingExamTests.writePNG(red: 65, green: 43, blue: 21, to: outfit)
        try FittingExamTests.writePNG(red: 201, green: 20, blue: 20, to: out1)
        try FittingExamTests.writePNG(red: 20, green: 201, blue: 20, to: out2)

        // Find a blindSeed where randomized presentation puts `.on` on the left so we prove
        // execution runs `.on` first rather than hardwiring `.off` first.
        var chosenExam: FittingExam?
        for seed: UInt64 in 1 ... 30 {
            let candidate = try FittingExam.plan(FittingExam.PlanSpec(
                run: fixture.run, checkpointPath: fixture.checkpoint, kind: .outfit, seeds: [5], frames: 5,
                cases: [FittingExam.CaseSpec(
                    customer: "Dóra", wearer: "Einar", thing: "Trench Coat", pose: "front",
                    isHeldOut: true, personPhoto: person, referencePhoto: outfit,
                    targetPhoto: nil, prompt: "FIT7 <Subject 1> wears the outfit in <Picture 2>."
                )],
                projectFolder: fixture.project, blindSeed: seed
            ))
            let pair = try #require(candidate.blindPairs.first)
            if candidate.take(forCode: pair.left)?.arm == .on {
                chosenExam = candidate
                break
            }
        }
        let exam = try #require(chosenExam)
        try exam.save(in: fixture.project)
        let pair = try #require(exam.blindPairs.first)

        let mock = try FittingExamMockComfy(
            expectedLoRA: "conceptstudio/\(fixture.checkpointDigest).safetensors",
            outputFiles: [Data(contentsOf: out1), Data(contentsOf: out2)]
        )
        let urlSession = mock.makeSession()
        defer { urlSession.invalidateAndCancel() }
        let review = try env.session.fittingExamPairReview(exam, pair: pair.pair, in: fixture.project)
        let job = try await env.session.queueFittingExamPair(
            review: review, in: fixture.project, session: urlSession, pollInterval: .milliseconds(1)
        )
        let graphs = mock.state.withLock { $0.submittedGraphs }
        #expect(graphs.count == 2)
        let firstRows = H3CockpitGraph.value(at: CockpitLoRAValues.rows, in: graphs[0])?
            .objectValue?["__value__"]?.arrayValue ?? []
        let secondRows = H3CockpitGraph.value(at: CockpitLoRAValues.rows, in: graphs[1])?
            .objectValue?["__value__"]?.arrayValue ?? []
        #expect(firstRows.first?.objectValue?["name"]?.stringValue
            == "conceptstudio/\(fixture.checkpointDigest).safetensors")
        #expect(secondRows.isEmpty)
        let recordedJob = try #require(env.session.compute.jobs.records.first { $0.id == job.id })
        #expect(!recordedJob.detail.contains(pair.left) && !recordedJob.detail.contains(pair.right))
    }

    @Test func lostPostReplyPersistsClientIDBlocksDoubleSpendAndRecoversBothHalves() async throws {
        let fixture = try FittingExamTests.makeFixture(role: .outfit)
        defer { try? FileManager.default.removeItem(at: fixture.project) }
        let env = try await FittingExamTests.makeSessionWithRenderPod(project: fixture.project)
        defer { env.cleanup() }

        let saved = try makeSavedPairExam(fixture: fixture, name: "lost-reply")
        let exam = saved.exam, pair = saved.pair, out1 = saved.out1, out2 = saved.out2
        let mock = try FittingExamMockComfy(
            expectedLoRA: "conceptstudio/\(fixture.checkpointDigest).safetensors",
            outputFiles: [Data(contentsOf: out1), Data(contentsOf: out2)],
            dropReplyOnSubmitIndex: 0,
            blockRecoveryQueries: true
        )
        let urlSession = mock.makeSession()
        defer { urlSession.invalidateAndCancel() }
        let review = try env.session.fittingExamPairReview(exam, pair: pair.pair, in: fixture.project)

        await #expect(throws: Error.self) {
            _ = try await env.session.queueFittingExamPair(
                review: review, in: fixture.project, session: urlSession, pollInterval: .milliseconds(1)
            )
        }
        // State stays .unknown (never .failed) with persisted clientID + submittedAt on disk.
        let jobAfterDrop = try #require(env.session.compute.jobs.records.last)
        #expect(jobAfterDrop.state == .unknown)
        let stateFile = try FittingExam.stateFileURL(examID: exam.id, in: fixture.project)
        let persisted = try FittingExam.load(from: stateFile)
        let leftTake = try #require(persisted.take(forCode: pair.left))
        #expect(leftTake.clientID != nil && leftTake.submittedAt != nil && leftTake.promptID == nil)
        #expect(persisted.pairHasPendingSubmission(pair, in: fixture.project))
        #expect(mock.state.withLock { $0.submittedGraphs.count } == 1)

        // Retrying queueFittingExamPair must refuse and NEVER send a second POST for take 1.
        await #expect(throws: Error.self) {
            _ = try await env.session.queueFittingExamPair(
                review: review, in: fixture.project, session: urlSession, pollInterval: .milliseconds(1)
            )
        }
        #expect(mock.state.withLock { $0.submittedGraphs.count } == 1)

        // Restore recovery queries: recoverFittingExamPair reconciles take 1 by clientID (zero re-POST),
        // collects take 1, then resumes & completes the unsubmitted second half!
        mock.state.withLock {
            $0.blockRecoveryQueries = false
            $0.dropReplyOnSubmitIndex = nil
        }
        try await env.session.recoverFittingExamPair(
            jobAfterDrop, in: fixture.project, session: urlSession, pollInterval: .milliseconds(1)
        )
        #expect(mock.state.withLock { $0.submittedGraphs.count } == 2)
        let recoveredJob = try #require(env.session.compute.jobs.records.first { $0.id == jobAfterDrop.id })
        #expect(recoveredJob.state == .done)
        let completed = try FittingExam.load(from: stateFile)
        #expect(completed.pairHasVerifiedOutputs(pair, in: fixture.project))
        #expect(!completed.pairHasPendingSubmission(pair, in: fixture.project))
    }

    @Test func interruptedDownloadAndReopenBetweenHalvesCollectByPromptIDWithoutRepost() async throws {
        let fixture = try FittingExamTests.makeFixture(role: .outfit)
        defer { try? FileManager.default.removeItem(at: fixture.project) }
        let env = try await FittingExamTests.makeSessionWithRenderPod(project: fixture.project)
        defer { env.cleanup() }

        let saved = try makeSavedPairExam(fixture: fixture, name: "interrupted-dl")
        let exam = saved.exam, pair = saved.pair, out1 = saved.out1, out2 = saved.out2
        let mock = try FittingExamMockComfy(
            expectedLoRA: "conceptstudio/\(fixture.checkpointDigest).safetensors",
            outputFiles: [Data(contentsOf: out1), Data(contentsOf: out2)],
            failDownloadOnPromptID: "prompt-1"
        )
        let urlSession = mock.makeSession()
        defer { urlSession.invalidateAndCancel() }
        let review = try env.session.fittingExamPairReview(exam, pair: pair.pair, in: fixture.project)

        await #expect(throws: Error.self) {
            _ = try await env.session.queueFittingExamPair(
                review: review, in: fixture.project, session: urlSession, pollInterval: .milliseconds(1)
            )
        }
        let jobAfterInterrupt = try #require(env.session.compute.jobs.records.last)
        #expect(jobAfterInterrupt.state == .collecting)
        let stateFile = try FittingExam.stateFileURL(examID: exam.id, in: fixture.project)
        let midExam = try FittingExam.load(from: stateFile)
        #expect(midExam.take(forCode: pair.left)?.promptID == "prompt-1")
        #expect(midExam.take(forCode: pair.right)?.hasPendingSubmission == false)
        #expect(mock.state.withLock { $0.submittedGraphs.count } == 1)

        // Cannot double-queue while take 1 has a persisted promptID.
        await #expect(throws: Error.self) {
            _ = try await env.session.queueFittingExamPair(
                review: review, in: fixture.project, session: urlSession, pollInterval: .milliseconds(1)
            )
        }
        #expect(mock.state.withLock { $0.submittedGraphs.count } == 1)

        // Restore download and recover: collects prompt-1 without re-POSTing, then submits take 2!
        mock.state.withLock { $0.failDownloadOnPromptID = nil }
        try await env.session.recoverFittingExamPair(
            jobAfterInterrupt, in: fixture.project, session: urlSession, pollInterval: .milliseconds(1)
        )
        #expect(mock.state.withLock { $0.submittedGraphs.count } == 2)
        let finished = try FittingExam.load(from: stateFile)
        #expect(finished.pairHasVerifiedOutputs(pair, in: fixture.project))
        let doneJob = try #require(env.session.compute.jobs.records.first { $0.id == jobAfterInterrupt.id })
        #expect(doneJob.state == .done)
    }

    @Test func reopenBetweenHalvesAllowsPartialAssessmentWithoutOrderAndResumesRemainingHalf() async throws {
        let fixture = try FittingExamTests.makeFixture(role: .outfit)
        defer { try? FileManager.default.removeItem(at: fixture.project) }
        let env = try await FittingExamTests.makeSessionWithRenderPod(project: fixture.project)
        defer { env.cleanup() }

        let saved = try makeSavedPairExam(fixture: fixture, name: "reopen-halves")
        // Take 1 finishes; take 2 receives an explicit 400 rejection (confirmed unsubmitted).
        let mock1 = try FittingExamMockComfy(
            expectedLoRA: "conceptstudio/\(fixture.checkpointDigest).safetensors",
            outputFiles: [Data(contentsOf: saved.out1)],
            failOnSubmitIndex: 1
        )
        let session1 = mock1.makeSession()
        defer { session1.invalidateAndCancel() }
        let review = try env.session.fittingExamPairReview(saved.exam, pair: saved.pair.pair, in: fixture.project)
        await #expect(throws: Error.self) {
            _ = try await env.session.queueFittingExamPair(
                review: review, in: fixture.project, session: session1, pollInterval: .milliseconds(1)
            )
        }
        // Explicit 4xx rejection clears take 2 pending metadata and marks job .failed (distinguished from .unknown).
        let rejectedJob = try #require(env.session.compute.jobs.records.last)
        #expect(rejectedJob.state == .failed)
        let stateFile = try FittingExam.stateFileURL(examID: saved.exam.id, in: fixture.project)
        var reopened = try FittingExam.load(from: stateFile)
        #expect(reopened.isOutputVerified(forCode: saved.pair.left, in: fixture.project))
        #expect(!reopened.isOutputVerified(forCode: saved.pair.right, in: fixture.project))
        #expect(!reopened.pairHasPendingSubmission(saved.pair, in: fixture.project))

        // Partial blind assessment works on the verified half without revealing arm order.
        try reopened.recordAssessment(
            FittingExam.TakeAssessment(
                code: saved.pair.left, rejectedReason: "slight cuff blur", hasTarget: false, checks: [:]
            ),
            in: fixture.project
        )
        try reopened.save(in: fixture.project)

        // Simulate reopening between halves on a running job and resuming take 2 only (ZERO re-POST of take 1).
        let mock2 = try FittingExamMockComfy(
            expectedLoRA: "conceptstudio/\(fixture.checkpointDigest).safetensors",
            outputFiles: [Data(contentsOf: saved.out2)]
        )
        let session2 = mock2.makeSession()
        defer { session2.invalidateAndCancel() }
        try await env.session.recoverFittingExamPair(
            rejectedJob, in: fixture.project, session: session2, pollInterval: .milliseconds(1)
        )
        #expect(mock2.state.withLock { $0.submittedGraphs.count } == 1)
        let finalExam = try FittingExam.load(from: stateFile)
        #expect(finalExam.pairHasVerifiedOutputs(saved.pair, in: fixture.project))
        #expect(finalExam.assessments.first { $0.code == saved.pair.left }?.rejectedReason == "slight cuff blur")
    }

    @Test func savedMovieVanishingBetweenReviewAndEnqueueRefusesBeforeStagingWithZeroPosts() async throws {
        let fixture = try FittingExamTests.makeFixture(role: .outfit)
        defer { try? FileManager.default.removeItem(at: fixture.project) }
        let env = try await FittingExamTests.makeSessionWithRenderPod(project: fixture.project)
        defer { env.cleanup() }

        let saved = try makeSavedPairExam(fixture: fixture, name: "vanish-after-review")
        let mock1 = try FittingExamMockComfy(
            expectedLoRA: "conceptstudio/\(fixture.checkpointDigest).safetensors",
            outputFiles: [Data(contentsOf: saved.out1)],
            failOnSubmitIndex: 1
        )
        let session1 = mock1.makeSession()
        defer { session1.invalidateAndCancel() }
        let initialReview = try env.session.fittingExamPairReview(
            saved.exam, pair: saved.pair.pair, in: fixture.project
        )
        await #expect(throws: Error.self) {
            _ = try await env.session.queueFittingExamPair(
                review: initialReview, in: fixture.project, session: session1, pollInterval: .milliseconds(1)
            )
        }
        #expect(mock1.state.withLock { $0.submittedGraphs.count } == 1)

        // Review sees take 1 verified and approves ONLY the remaining take (1 take).
        let model = FittingExamModel(
            session: env.session, run: fixture.run,
            checkpointPath: fixture.checkpoint, projectFolder: fixture.project
        )
        model.load()
        model.openPairReview(pair: saved.pair.pair)
        let oneTakeReview = try #require(model.activeReview)
        #expect(oneTakeReview.pendingTakeCount == 1)
        #expect(oneTakeReview.approvedTakeCodes == [saved.pair.right])

        // Delete take 1's saved movie AFTER review and BEFORE queueing!
        let stateFile = try FittingExam.stateFileURL(examID: saved.exam.id, in: fixture.project)
        let midExam = try FittingExam.load(from: stateFile)
        let savedPath = try #require(midExam.take(forCode: saved.pair.left)?.recordedOutput?.relativePath)
        let savedURL = try #require(
            ReferenceAssetPaths.confinedURL(relativePath: savedPath, in: fixture.project, requireExisting: true)
        )
        try FileManager.default.removeItem(at: savedURL)

        let mock2 = try FittingExamMockComfy(
            expectedLoRA: "conceptstudio/\(fixture.checkpointDigest).safetensors",
            outputFiles: [Data(contentsOf: saved.out2)]
        )
        let session2 = mock2.makeSession()
        defer { session2.invalidateAndCancel() }
        await model.queueReviewedPair(oneTakeReview, urlSession: session2, pollInterval: .milliseconds(1))
        #expect(model.errorMessage?.contains("missing or changed") == true)
        #expect(mock2.state.withLock { $0.submittedGraphs.isEmpty })
        #expect(mock2.state.withLock { $0.uploadedImages.isEmpty })
        // Opening a fresh review also refuses while the collected movie is missing on disk.
        #expect(throws: Error.self) {
            _ = try env.session.fittingExamPairReview(midExam, pair: saved.pair.pair, in: fixture.project)
        }
    }

    @Test func savedMovieVanishingBeforeRecoveryNeverRepostsCollectedTakeAndRescuesPendingHalf() async throws {
        let fixture = try FittingExamTests.makeFixture(role: .outfit)
        defer { try? FileManager.default.removeItem(at: fixture.project) }
        let env = try await FittingExamTests.makeSessionWithRenderPod(project: fixture.project)
        defer { env.cleanup() }

        let saved = try makeSavedPairExam(fixture: fixture, name: "vanish-during-recovery")
        // Take 1 finishes and saves; take 2 submits ("prompt-2") and download is interrupted.
        let mock = try FittingExamMockComfy(
            expectedLoRA: "conceptstudio/\(fixture.checkpointDigest).safetensors",
            outputFiles: [Data(contentsOf: saved.out1), Data(contentsOf: saved.out2)],
            failDownloadOnPromptID: "prompt-2"
        )
        let urlSession = mock.makeSession()
        defer { urlSession.invalidateAndCancel() }
        let review = try env.session.fittingExamPairReview(saved.exam, pair: saved.pair.pair, in: fixture.project)
        await #expect(throws: Error.self) {
            _ = try await env.session.queueFittingExamPair(
                review: review, in: fixture.project, session: urlSession, pollInterval: .milliseconds(1)
            )
        }
        let collectingJob = try #require(env.session.compute.jobs.records.last)
        #expect(collectingJob.state == .collecting)
        #expect(mock.state.withLock { $0.submittedGraphs.count } == 2)

        // Delete take 1's saved movie BEFORE recovery runs.
        let stateFile = try FittingExam.stateFileURL(examID: saved.exam.id, in: fixture.project)
        let midExam = try FittingExam.load(from: stateFile)
        let savedPath = try #require(midExam.take(forCode: saved.pair.left)?.recordedOutput?.relativePath)
        let savedURL = try #require(
            ReferenceAssetPaths.confinedURL(relativePath: savedPath, in: fixture.project, requireExisting: true)
        )
        try FileManager.default.removeItem(at: savedURL)

        mock.state.withLock { $0.failDownloadOnPromptID = nil }
        await #expect(throws: Error.self) {
            try await env.session.recoverFittingExamPair(
                collectingJob, in: fixture.project, session: urlSession, pollInterval: .milliseconds(1)
            )
        }
        // ZERO repeat POST for vanished take 1, ZERO extra POST for take 2, and paid take 2 is rescued!
        #expect(mock.state.withLock { $0.submittedGraphs.count } == 2)
        let afterRecovery = try FittingExam.load(from: stateFile)
        #expect(afterRecovery.isOutputVerified(forCode: saved.pair.right, in: fixture.project))
        #expect(!afterRecovery.isOutputVerified(forCode: saved.pair.left, in: fixture.project))
        let finalJob = try #require(env.session.compute.jobs.records.first { $0.id == collectingJob.id })
        #expect(finalJob.state == .failed)
    }

    @Test func savedMovieVanishingBeforeUnsubmittedRecoveryOrWaitingDispatchRefusesBeforeStaging() async throws {
        let fixture = try FittingExamTests.makeFixture(role: .outfit)
        defer { try? FileManager.default.removeItem(at: fixture.project) }
        let env = try await FittingExamTests.makeSessionWithRenderPod(project: fixture.project)
        defer { env.cleanup() }

        let saved = try makeSavedPairExam(fixture: fixture, name: "vanish-unsubmitted-recovery")
        let mock1 = try FittingExamMockComfy(
            expectedLoRA: "conceptstudio/\(fixture.checkpointDigest).safetensors",
            outputFiles: [Data(contentsOf: saved.out1)],
            failOnSubmitIndex: 1
        )
        let session1 = mock1.makeSession()
        defer { session1.invalidateAndCancel() }
        let initialReview = try env.session.fittingExamPairReview(
            saved.exam, pair: saved.pair.pair, in: fixture.project
        )
        await #expect(throws: Error.self) {
            _ = try await env.session.queueFittingExamPair(
                review: initialReview, in: fixture.project, session: session1, pollInterval: .milliseconds(1)
            )
        }
        let interruptedJob = try #require(env.session.compute.jobs.records.last)

        // Prepare a waiting 1-take job bound to the intact state, then delete take 1's saved movie.
        let stateFile = try FittingExam.stateFileURL(examID: saved.exam.id, in: fixture.project)
        let intactExam = try FittingExam.load(from: stateFile)
        let oneTakeApproval = try env.session.fittingExamPairReview(
            intactExam, pair: saved.pair.pair, in: fixture.project
        ).requireApprovedRender()
        var waitingJob = ComputeJob(kind: .render, origin: fixture.project)
        waitingJob.request = .fittingExamPair(oneTakeApproval)
        waitingJob.budget = oneTakeApproval.quote.budget
        let queuedWaiting = try env.session.compute.jobs.enqueue(waitingJob, in: fixture.project)

        let savedPath = try #require(intactExam.take(forCode: saved.pair.left)?.recordedOutput?.relativePath)
        let savedURL = try #require(
            ReferenceAssetPaths.confinedURL(relativePath: savedPath, in: fixture.project, requireExisting: true)
        )
        try FileManager.default.removeItem(at: savedURL)

        let mock2 = try FittingExamMockComfy(
            expectedLoRA: "conceptstudio/\(fixture.checkpointDigest).safetensors",
            outputFiles: [Data(contentsOf: saved.out2)]
        )
        let session2 = mock2.makeSession()
        defer { session2.invalidateAndCancel() }

        // Recovery of the interrupted 2-take job must refuse before staging with zero repeat POST.
        await #expect(throws: Error.self) {
            try await env.session.recoverFittingExamPair(
                interruptedJob, in: fixture.project, session: session2, pollInterval: .milliseconds(1)
            )
        }
        // Dispatch of the pre-enqueued waiting 1-take job must also refuse before staging with zero POST.
        await #expect(throws: Error.self) {
            try await env.session.runFittingExamPair(
                queuedWaiting, in: fixture.project, session: session2, pollInterval: .milliseconds(1)
            )
        }
        #expect(mock2.state.withLock { $0.submittedGraphs.isEmpty })
        #expect(mock2.state.withLock { $0.uploadedImages.isEmpty })
        let failedWaiting = try #require(env.session.compute.jobs.records.first { $0.id == queuedWaiting.id })
        #expect(failedWaiting.state == .failed)
    }

    private struct SavedPairFixture {
        let exam: FittingExam
        let pair: FittingExam.BlindPair
        let out1: URL
        let out2: URL
    }

    private func makeSavedPairExam(
        fixture: FittingExamTests.Fixture, name: String
    ) throws -> SavedPairFixture {
        let ext = fixture.project.appendingPathComponent(name, isDirectory: true)
        let person = ext.appendingPathComponent("person.png")
        let outfit = ext.appendingPathComponent("outfit.png")
        let out1 = ext.appendingPathComponent("out-1.png")
        let out2 = ext.appendingPathComponent("out-2.png")
        try FittingExamTests.writePNG(red: 31, green: 32, blue: 33, to: person)
        try FittingExamTests.writePNG(red: 41, green: 42, blue: 43, to: outfit)
        try FittingExamTests.writePNG(red: 190, green: 25, blue: 25, to: out1)
        try FittingExamTests.writePNG(red: 25, green: 190, blue: 25, to: out2)
        let exam = try FittingExam.plan(FittingExam.PlanSpec(
            run: fixture.run, checkpointPath: fixture.checkpoint, kind: .outfit, seeds: [13], frames: 5,
            cases: [FittingExam.CaseSpec(
                customer: "Katla", wearer: "Björn", thing: "Wool Overcoat", pose: "front",
                isHeldOut: true, personPhoto: person, referencePhoto: outfit,
                targetPhoto: nil, prompt: "FIT7 <Subject 1> wears the outfit in <Picture 2>."
            )],
            projectFolder: fixture.project
        ))
        try exam.save(in: fixture.project)
        return try SavedPairFixture(exam: exam, pair: #require(exam.blindPairs.first), out1: out1, out2: out2)
    }
}
