import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

@Suite("Fitting exam Serverless recovery and blind execution order", .serialized)
@MainActor struct FittingExamRecoveryTests {
    @MainActor private struct Setup {
        let fixture: FittingExamTests.Fixture
        let env: FittingExamTests.QueueFixture
        let exam: FittingExam
        let pair: FittingExam.BlindPair
        let review: FittingExam.PairRenderReview
        var session: StudioSession {
            env.session
        }

        var wire: FittingQueueWire {
            env.backend
        }

        var folder: URL {
            fixture.project
        }

        func close() {
            env.cleanup()
            try? FileManager.default.removeItem(at: folder)
        }

        func saved() throws -> FittingExam {
            try FittingExam.load(from: FittingExam.stateFileURL(examID: exam.id, in: folder))
        }

        @discardableResult
        func submit(_ next: FittingExam.PairRenderReview? = nil) async throws -> ComputeJob {
            try await session.queueFittingExamPair(
                review: next ?? review, in: folder, token: "fixture", hubTransport: wire
            )
        }

        func deleteLeft() throws {
            let relative = try #require(saved().take(forCode: pair.left)?.recordedOutput?.relativePath)
            try FileManager.default.removeItem(at: folder.appendingPathComponent(relative))
        }
    }

    private func setup() async throws -> Setup {
        let fixture = try FittingExamTests.makeFixture()
        let env = try FittingExamTests.makeQueue(project: fixture.project)
        let person = fixture.project.appendingPathComponent("person.png")
        let outfit = fixture.project.appendingPathComponent("outfit.png")
        try FittingExamTests.writePNG(red: 31, green: 32, blue: 33, to: person)
        try FittingExamTests.writePNG(red: 41, green: 42, blue: 43, to: outfit)
        for seed: UInt64 in 1 ... 30 {
            let exam = try FittingExam.plan(FittingExam.PlanSpec(
                run: fixture.run, checkpointPath: fixture.checkpoint, kind: .outfit, seeds: [13], frames: 124,
                cases: [FittingExam.CaseSpec(
                    customer: "Katla", wearer: "Björn", thing: "Wool Overcoat", pose: "front",
                    isHeldOut: true, personPhoto: person, referencePhoto: outfit,
                    targetPhoto: nil, prompt: "FIT7 <Subject 1> wears the outfit in <Picture 2>."
                )],
                projectFolder: fixture.project, blindSeed: seed
            ))
            let pair = try #require(exam.blindPairs.first)
            guard exam.take(forCode: pair.left)?.arm == .on else { continue }
            try exam.save(in: fixture.project)
            let review = try await env.session.fittingExamPairReview(exam, pair: pair.pair, in: fixture.project)
            return Setup(fixture: fixture, env: env, exam: exam, pair: pair, review: review)
        }
        throw StudioError.message("Expected a randomized pair with the treatment on the left.")
    }

    @Test func lostAcknowledgementBlocksAnotherSubmissionAndExpiresWithoutRetry() async throws {
        let test = try await setup()
        defer { test.close() }
        await test.wire.setFault(.lostID(0))
        await #expect(throws: Error.self) { try await test.submit() }
        var job = try #require(test.session.compute.jobs.records.last)
        #expect(job.state == .unknown && job.remoteID == nil)
        let saved = try test.saved()
        #expect(saved.take(forCode: test.pair.left)?.hasPendingSubmission == true)
        #expect(saved.take(forCode: test.pair.right)?.hasPendingSubmission == false)
        await #expect(throws: Error.self) { try await test.submit() }
        await #expect(throws: Error.self) {
            try await test.session.recoverFittingExamPair(job, in: test.folder)
        }
        job.serverlessExpiry = .distantPast
        test.session.compute.jobs.restore([job])
        try await test.session.recoverFittingExamPair(job, in: test.folder)
        #expect(test.session.compute.jobs.records.last?.state == .failed)
        #expect(try !test.saved().pairHasPendingSubmission(test.pair, in: test.folder))
        #expect(await test.wire.submissions.count == 1)
    }

    @Test func interruptedFirstDownloadOnlyCollectsOriginalTicketThenRequestsFreshSingleQuote() async throws {
        let test = try await setup()
        defer { test.close() }
        await test.wire.setFault(.disconnect(0))
        await #expect(throws: Error.self) { try await test.submit() }
        let reopened = test.env.reopen(test.folder)
        let job = try #require(reopened.compute.jobs.records.last)
        #expect(job.state == .retained && job.remoteID == "ticket-0")
        let payload = try #require(await test.wire.submissions.first)
        let input = try #require(JSONValue(parsing: payload).objectValue?["input"]?.objectValue)
        let assets = try #require(input["assets"]?.objectValue)
        #expect(assets.count == 3)
        #expect(try test.saved().take(forCode: test.pair.left)?.promptID == "ticket-0")
        await test.wire.setFault(nil)
        await reopened.collectFinishedServerlessRenders()
        let saved = try test.saved()
        #expect(saved.isOutputVerified(forCode: test.pair.left, in: test.folder))
        #expect(await test.wire.submissions.count == 1)
        let review = try await reopened.fittingExamPairReview(saved, pair: test.pair.pair, in: test.folder)
        #expect(review.approvedTakeCodes == [test.pair.right])
        let second = try await reopened.queueFittingExamPair(
            review: review, in: test.folder, token: "fixture", hubTransport: test.wire
        )
        #expect(second.state == .done && second.cost == 0.005)
        #expect(await test.wire.submissions.count == 2)
        #expect(try test.saved().pairHasVerifiedOutputs(test.pair, in: test.folder))
    }

    @Test(arguments: [false, true])
    func reopenBetweenPairMembersKeepsFirstMovieAndNeverSubmitsSecond(savedAttempt: Bool) async throws {
        let test = try await setup()
        defer { test.close() }
        await test.wire.setFault(.disconnect(0))
        await #expect(throws: Error.self) { try await test.submit() }
        var row = try #require(test.session.compute.jobs.records.last)
        let approval = try test.review.requireApprovedRender()
        await test.wire.setFault(nil)
        try await test.session.collectFittingTake(row, approval: approval, in: test.folder)
        var exam = try test.saved()
        let first = try #require(exam.take(forCode: test.pair.left))
        let movie = try #require(first.recordedOutput)
        let endpoint = try #require(first.serverless?.endpoint)

        // Recreate the handoff after the first download, on either side of saving the next local receipt.
        row.state = .submitted
        row.finishedAt = nil
        test.session.compute.jobs.restore([row])
        try test.session.compute.jobs.advanceToRenderer(row.id, encoderJob: "ticket-0", endpoint: endpoint.queueURL)
        if savedAttempt {
            let attempt = UUID()
            try exam.saveSubmission(for: test.pair.right, in: test.folder) {
                $0.serverless = .init(computeID: row.id, endpoint: endpoint, attempt: attempt)
                $0.submittedAt = Date()
                $0.clientID = attempt
            }
        }
        let reopened = test.env.reopen(test.folder)
        let job = try #require(reopened.compute.jobs.records.last)
        #expect(job.state == .preparing && job.remoteID == nil)
        await reopened.collectFinishedServerlessRenders()
        await reopened.collectFinishedServerlessRenders()
        #expect(reopened.compute.jobs.records.last?.state == .failed)
        #expect(reopened.compute.jobs.records.last?.cost == 0.005)
        let saved = try test.saved()
        #expect(!saved.pairHasPendingSubmission(test.pair, in: test.folder))
        #expect(saved.isOutputVerified(forCode: test.pair.left, in: test.folder))
        #expect(saved.take(forCode: test.pair.left)?.recordedOutput?.sha256 == movie.sha256)
        let review = try await reopened.fittingExamPairReview(saved, pair: test.pair.pair, in: test.folder)
        #expect(review.approvedTakeCodes == [test.pair.right])
        #expect(await test.wire.submissions.count == 1)
    }

    @Test(arguments: [true, false])
    func singleTakeApprovalNeverWidensAndPreservesTheFirstJudgement(delete: Bool) async throws {
        let test = try await setup()
        defer { test.close() }
        await test.wire.setFault(.reject(1))
        await #expect(throws: Error.self) { try await test.submit() }
        #expect(test.session.compute.jobs.records.last?.state == .failed)
        var saved = try test.saved()
        #expect(!saved.pairHasPendingSubmission(test.pair, in: test.folder))
        try saved.recordAssessment(
            .init(code: test.pair.left, rejectedReason: "Cuff blur", hasTarget: false, checks: [:]), in: test.folder
        )
        try saved.save(in: test.folder)
        let review = try await test.session.fittingExamPairReview(saved, pair: 1, in: test.folder)
        #expect(review.approvedTakeCodes == [test.pair.right])
        await test.wire.setFault(nil)
        if delete {
            try test.deleteLeft()
            await #expect(throws: Error.self) { try await test.submit(review) }
            await #expect(throws: Error.self) {
                try await test.session.fittingExamPairReview(saved, pair: 1, in: test.folder)
            }
            #expect(await test.wire.submissions.count == 1)
        } else {
            try await test.submit(review)
            #expect(await test.wire.submissions.count == 2)
            let final = try test.saved()
            #expect(final.pairHasVerifiedOutputs(test.pair, in: test.folder))
            #expect(final.assessments.first?.rejectedReason == "Cuff blur")
        }
    }

    @Test func missingFirstMovieDoesNotBlockRecoveryOfPaidSecondTake() async throws {
        let test = try await setup()
        defer { test.close() }
        await test.wire.setFault(.disconnect(1))
        await #expect(throws: Error.self) { try await test.submit() }
        let job = try #require(test.session.compute.jobs.records.last)
        #expect(job.remoteID == "ticket-1")
        try test.deleteLeft()
        await test.wire.setFault(nil)
        await #expect(throws: Error.self) {
            try await test.session.recoverFittingExamPair(job, in: test.folder)
        }
        #expect(try test.saved().isOutputVerified(forCode: test.pair.right, in: test.folder))
        #expect(await test.wire.submissions.count == 2)
        #expect(test.session.compute.jobs.records.last?.state == .failed)
    }

    @Test(arguments: ["rate", "image", "account", "reference", "checkpoint"])
    func staleApprovalIsRefusedBeforePosting(_ fault: String) async throws {
        let test = try await setup()
        defer { test.close() }
        switch fault {
        case "rate": await test.wire.setFault(.rate)
        case "image": await test.wire.setFault(.changedImage)
        case "account": test.session.gpu.provider = RunPodProvider(key: "changed", transport: test.wire)
        case "reference":
            let file = test.exam.transfers[0].personReference.relativePath
            try Data("changed".utf8).write(to: test.folder.appendingPathComponent(file))
        default:
            let file = try #require(test.fixture.run.localSavedFolder)
            let checkpoint = URL(fileURLWithPath: file).appendingPathComponent(test.fixture.checkpoint)
            try Data("changed".utf8).write(to: checkpoint)
        }
        await #expect(throws: Error.self) { try await test.submit() }
        #expect(await test.wire.submissions.isEmpty)
    }

    @Test func stopOnlyCancelsTheOriginalTicketAndNeverStartsTheOtherArm() async throws {
        let test = try await setup()
        defer { test.close() }
        let entered = AsyncStream<Void>.makeStream()
        await test.wire.setFault(.pause(entered.continuation))
        let started = test.session.perform("Fitting exam", usesPod: false) {
            defer { entered.continuation.finish() }
            try await test.submit()
        }
        try #require(started)
        var signals = entered.stream.makeAsyncIterator()
        _ = await signals.next()
        let row = try #require(test.session.compute.jobs.records.last)
        #expect(row.canRequestHubStop && row.remoteID == "ticket-0")
        await test.session.stopServerlessWork()
        #expect(await test.wire.cancellations == ["ticket-0"])
        #expect(await test.wire.submissions.count == 1)
        #expect(test.session.compute.jobs.records.last?.state == .failed)
        #expect(try !test.saved().pairHasPendingSubmission(test.pair, in: test.folder))
    }

    @Test func corruptStreamCannotBecomeAScoredOutput() async throws {
        let test = try await setup()
        defer { test.close() }
        await test.wire.setFault(.corrupt)
        await #expect(throws: Error.self) { try await test.submit() }
        #expect(await test.wire.submissions.count == 1)
        #expect(try test.saved().take(forCode: test.pair.left)?.recordedOutput == nil)
        #expect(test.session.compute.jobs.records.last?.state == .failed)
    }
}
