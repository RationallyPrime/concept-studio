import ConceptCore
import Foundation

private struct StagedExamInputs {
    let personStaged: String
    let secondStaged: String
    let adapterStaged: String?
}

private struct PairExecutionContext {
    let approval: FittingExam.ApprovedPairRender
    let transfer: FittingExam.Transfer
    let approvedTakes: [FittingExam.PlannedTake]
    let job: ComputeJob
    let leaseID: String
    let endpoint: URL
    let client: CockpitComfyClient
    let run: H3CockpitRun
    let projectFolder: URL
    let pollInterval: Duration

    var pair: Int {
        approval.pair
    }

    var quote: ProductionOperationQuote {
        approval.quote
    }

    var stepCount: Int {
        approvedTakes.count
    }
}

extension StudioSession {
    func fittingExamQuote() -> ProductionOperationQuote? {
        ProductionOperationQuote(rental: compute.rental)
    }

    func fittingExamPairReview(
        _ exam: FittingExam,
        pair: Int,
        in projectFolder: URL
    ) throws -> FittingExam.PairRenderReview {
        try exam.renderReview(for: pair, in: projectFolder, quote: fittingExamQuote())
    }

    /// Validates a reviewed blind pair approval, binds the exact approved take set and settings onto
    /// `ComputeJobRequest.fittingExamPair`, and runs it on the approved H3 ComfyUI render pod.
    @discardableResult
    func queueFittingExamPair(
        review: FittingExam.PairRenderReview,
        in projectFolder: URL,
        session: URLSession = .shared,
        pollInterval: Duration = .seconds(2)
    ) async throws -> ComputeJob {
        let approval = try review.requireApprovedRender()
        let jobs = compute.jobs
        guard !demoMode, compute.store.failure == nil,
              !jobs.records.contains(where: { $0.state.occupiesGPU || $0.state == .waiting }),
              approval.quote == ProductionOperationQuote(rental: compute.rental) else {
            throw StudioError.message(
                "Approve an H3 render pod in Compute and finish active jobs, then review the quote again."
            )
        }
        let stateFile = try FittingExam.stateFileURL(examID: approval.examID, in: projectFolder)
        let exam = try FittingExam.load(from: stateFile)
        guard let pairRecord = exam.blindPairs.first(where: { $0.pair == approval.pair }) else {
            throw StudioError.message("Fitting exam pair #\(approval.pair) could not be found.")
        }
        guard !exam.pairHasPendingSubmission(pairRecord, in: projectFolder) else {
            throw StudioError.message(
                "Pair #\(approval.pair) has a pending or uncertain GPU submission. Recover it in Compute first."
            )
        }
        let (transfer, approvedTakes) = try exam.verifyApprovedRender(
            approval, in: projectFolder, allowRecordedApprovedTakes: false, requireCollectedOutputsIntact: true
        )
        _ = try verifiedFittingCheckpointURL(for: exam, in: projectFolder)
        _ = try verifiedExamReferences(for: transfer, in: projectFolder)
        for take in approvedTakes {
            try H3CockpitGraph.checkStockSampling(in: take.ref2vaRequest.decodedGraph())
        }
        var job = ComputeJob(kind: .render, origin: projectFolder)
        job.request = .fittingExamPair(approval)
        job.budget = approval.quote.budget
        let takeWord = approvedTakes.count == 1 ? "take" : "takes"
        job.operationTitle = "Fitting exam pair \(approval.pair) (\(approvedTakes.count) Ref2VA \(takeWord))"
        let queued = try jobs.enqueue(job, in: projectFolder)
        try await runFittingExamPair(queued, in: projectFolder, session: session, pollInterval: pollInterval)
        return queued
    }

    func runFittingExamPair(
        _ job: ComputeJob,
        in projectFolder: URL,
        session: URLSession = .shared,
        pollInterval: Duration = .seconds(2)
    ) async throws {
        guard case let .fittingExamPair(approval) = job.request else {
            throw StudioError.message("Restore the fitting exam job request.")
        }
        let rental = compute.rental
        guard !demoMode, let lease = rental.renderLease,
              approval.quote == ProductionOperationQuote(rental: rental),
              job.budget == approval.quote.budget else {
            try compute.jobs.cancelWaiting(job.id)
            throw StudioError.message("The approved H3 render pod or price changed. Review the pair quote again.")
        }
        let run = fittingCockpitRun(in: projectFolder)
        let stateFile = try FittingExam.stateFileURL(examID: approval.examID, in: projectFolder)
        try run.admitRender(job.id, at: lease.endpoint, totalCeiling: approval.quote.budget)
        var exam: FittingExam
        let transfer: FittingExam.Transfer
        let approvedTakes: [FittingExam.PlannedTake]
        let client: CockpitComfyClient
        let staged: StagedExamInputs
        // Only pre-POST preparation may failUnsubmittedRender; once any take persists clientID/.unknown,
        // submission errors must preserve uncertain/submitted state so recovery never pays twice.
        do {
            exam = try FittingExam.load(from: stateFile)
            _ = try exam.verifyApprovedRender(
                approval, in: projectFolder, allowRecordedApprovedTakes: false, requireCollectedOutputsIntact: true
            )
            try await run.prepareRender(job.id, at: lease.endpoint)
            // Recheck exam, approved take set, and already-saved outputs immediately before staging.
            exam = try FittingExam.load(from: stateFile)
            let verified = try exam.verifyApprovedRender(
                approval, in: projectFolder, allowRecordedApprovedTakes: false, requireCollectedOutputsIntact: true
            )
            transfer = verified.transfer
            approvedTakes = verified.approvedTakes
            client = try CockpitComfyClient(baseURL: lease.endpoint, session: session)
            staged = try await stagePairInputs(
                exam: exam, transfer: transfer, approvedTakes: approvedTakes,
                jobID: job.id, rental: rental, client: client, projectFolder: projectFolder
            )
            guard approval.quote == ProductionOperationQuote(rental: rental),
                  compute.jobs.permitsDispatch(lease.id, nil) else {
                throw StudioError.message("The approved H3 render lease changed during staging.")
            }
        } catch {
            try run.failUnsubmittedRender(job.id, error: error)
            throw error
        }
        let ctx = PairExecutionContext(
            approval: approval, transfer: transfer, approvedTakes: approvedTakes, job: job,
            leaseID: lease.id, endpoint: lease.endpoint, client: client, run: run,
            projectFolder: projectFolder, pollInterval: pollInterval
        )
        try await driveRemainingTakes(exam: &exam, staged: staged, ctx: ctx)
    }

    func recoverFittingExamPair(
        _ job: ComputeJob,
        in projectFolder: URL,
        session: URLSession = .shared,
        pollInterval: Duration = .seconds(2)
    ) async throws {
        guard case let .fittingExamPair(approval) = job.request else {
            throw StudioError.message("Restore the fitting exam job request.")
        }
        let stateFile = try FittingExam.stateFileURL(examID: approval.examID, in: projectFolder)
        var exam = try FittingExam.load(from: stateFile)
        let (transfer, approvedTakes) = try exam.verifyApprovedRender(
            approval, in: projectFolder, allowRecordedApprovedTakes: true, requireCollectedOutputsIntact: false
        )
        let (_, allTakes) = try exam.pairTakes(for: approval.pair)
        if allTakes.allSatisfy({ exam.isOutputVerified(forCode: $0.blindCode, in: projectFolder) }) {
            clearSubmissionMetadata(for: allTakes, exam: &exam, in: projectFolder)
            try compute.jobs.update(job.id, state: .done, detail: "Pair #\(approval.pair) outputs are already saved.")
            return
        }
        if try compute.jobs.recoverPreparation(job, ifUnsubmitted: {
            guard approvedTakes.allSatisfy({ !$0.hasPendingSubmission && $0.recordedOutput == nil }),
                  job.remoteID == nil else { return false }
            return true
        }) { return }
        guard let lease = compute.rental.renderLease, job.podID == lease.id,
              approval.quote.podID == lease.id, approval.quote.lease == lease.controlNonce,
              approval.quote.combinedStart == (lease.controlNonce == nil
                  ? lease.start.timeIntervalSinceReferenceDate : nil) else {
            throw StudioError.message("Restore the original H3 pod to collect fitting exam pair #\(approval.pair).")
        }
        let client = try CockpitComfyClient(baseURL: lease.endpoint, session: session)
        let run = fittingCockpitRun(in: projectFolder)
        let ctx = PairExecutionContext(
            approval: approval, transfer: transfer, approvedTakes: approvedTakes, job: job,
            leaseID: lease.id, endpoint: lease.endpoint, client: client, run: run,
            projectFolder: projectFolder, pollInterval: pollInterval
        )
        try await driveRemainingTakes(exam: &exam, staged: nil, ctx: ctx)
    }

    private func driveRemainingTakes(
        exam: inout FittingExam,
        staged initialStaged: StagedExamInputs?,
        ctx: PairExecutionContext
    ) async throws {
        var staged = initialStaged
        var vanishedCollectedOutput = false
        for (offset, initial) in ctx.approvedTakes.enumerated() {
            let step = offset + 1
            let take = exam.take(forCode: initial.blindCode) ?? initial
            // Never POST an already-collected take even if its saved movie vanished from disk.
            if take.recordedOutput != nil {
                if exam.isOutputVerified(forCode: take.blindCode, in: ctx.projectFolder) {
                    clearSubmissionMetadata(for: [take], exam: &exam, in: ctx.projectFolder)
                } else {
                    vanishedCollectedOutput = true
                }
                continue
            }
            if let promptID = take.promptID {
                try await collectExamTake(
                    code: take.blindCode, step: step, promptID: promptID, exam: &exam, ctx: ctx
                )
                continue
            }
            if take.hasPendingSubmission {
                let recovered = try await reconcileUncertainTake(take: take, step: step, exam: &exam, ctx: ctx)
                try await collectExamTake(
                    code: take.blindCode, step: step, promptID: recovered, exam: &exam, ctx: ctx
                )
                continue
            }
            let readyStage: StagedExamInputs
            do {
                guard !vanishedCollectedOutput else {
                    throw StudioError.message(
                        "A previously collected output for pair #\(ctx.pair) is missing or changed on disk "
                            + "and will not be re-rendered automatically. Restore the saved file first."
                    )
                }
                _ = try exam.verifyApprovedRender(
                    ctx.approval, in: ctx.projectFolder,
                    allowRecordedApprovedTakes: true, requireCollectedOutputsIntact: true
                )
                guard ctx.quote == ProductionOperationQuote(rental: compute.rental),
                      compute.jobs.permitsDispatch(ctx.leaseID, nil) else {
                    throw StudioError.message("The approved H3 render pod or price changed before submitting.")
                }
                if let existing = staged {
                    readyStage = existing
                } else {
                    readyStage = try await stagePairInputs(
                        exam: exam, transfer: ctx.transfer, approvedTakes: ctx.approvedTakes,
                        jobID: ctx.job.id, rental: compute.rental, client: ctx.client,
                        projectFolder: ctx.projectFolder
                    )
                    staged = readyStage
                }
                try await ctx.run.approveRender(ctx.job.id, at: ctx.endpoint)
            } catch {
                if !hasAnyPendingTake(ctx.approvedTakes, in: exam, projectFolder: ctx.projectFolder) {
                    try? ctx.run.updateRender(ctx.job.id, .failed, detail: StudioSession.describe(error))
                }
                throw error
            }
            let graph = try buildStagedExamGraph(
                take: take,
                personStaged: readyStage.personStaged,
                secondStaged: readyStage.secondStaged,
                stagedAdapter: take.arm == .on ? readyStage.adapterStaged : nil,
                adapterStrength: exam.adapterStrength
            )
            try await submitAndCollectExamTake(take: take, step: step, graph: graph, exam: &exam, ctx: ctx)
        }
        let (_, allTakes) = try exam.pairTakes(for: ctx.pair)
        let missingCollected = vanishedCollectedOutput || allTakes.contains {
            $0.recordedOutput != nil && !exam.isOutputVerified(forCode: $0.blindCode, in: ctx.projectFolder)
        }
        if missingCollected {
            let reason = "A previously collected output for pair #\(ctx.pair) is missing or changed on disk "
                + "and was not re-rendered automatically. Restore the saved file."
            try? ctx.run.updateRender(ctx.job.id, .failed, detail: reason)
            throw StudioError.message(reason)
        }
        try compute.jobs.update(ctx.job.id, state: .done, detail: "Pair #\(ctx.pair) saved into blind fitting exam.")
        message = "Pair #\(ctx.pair) saved into blind fitting exam."
    }

    private func reconcileUncertainTake(
        take: FittingExam.PlannedTake,
        step: Int,
        exam: inout FittingExam,
        ctx: PairExecutionContext
    ) async throws -> String {
        let uncertainDetail = "Fitting exam pair #\(ctx.pair) (\(step)/\(ctx.stepCount)) submission is uncertain. "
            + "Check the original pod in Compute before retrying."
        try? ctx.run.updateRender(ctx.job.id, .unknown, detail: uncertainDetail)
        guard let clientID = take.clientID else {
            throw StudioError.message(uncertainDetail)
        }
        let recovered: String?
        do {
            recovered = try await ctx.client.recoverPromptID(clientID: clientID)
        } catch {
            throw StudioError.message(uncertainDetail)
        }
        guard let promptID = recovered else {
            throw StudioError.message(uncertainDetail)
        }
        try updateTakeSubmission(code: take.blindCode, exam: &exam, in: ctx.projectFolder) { $0.promptID = promptID }
        return promptID
    }

    private func submitAndCollectExamTake(
        take: FittingExam.PlannedTake,
        step: Int,
        graph: JSONObject,
        exam: inout FittingExam,
        ctx: PairExecutionContext
    ) async throws {
        let examDir = try exam.storageDirectory(in: ctx.projectFolder)
        let clientID = UUID()
        try AtomicFile.write(
            CockpitComfyClient.body(graph: graph, clientID: clientID),
            to: examDir.appendingPathComponent("submitted-\(take.blindCode).json")
        )
        try updateTakeSubmission(code: take.blindCode, exam: &exam, in: ctx.projectFolder) {
            $0.clientID = clientID
            $0.submittedAt = Date()
            $0.promptID = nil
        }
        try ctx.run.updateRender(
            ctx.job.id, .unknown,
            detail: "Confirming fitting exam pair #\(ctx.pair) (\(step)/\(ctx.stepCount))."
        )
        let promptID: String
        do {
            promptID = try await ctx.client.submit(graph: graph, clientID: clientID).id
        } catch let rejection as CockpitPromptRejection {
            try updateTakeSubmission(code: take.blindCode, exam: &exam, in: ctx.projectFolder) {
                $0.clientID = nil
                $0.submittedAt = nil
                $0.promptID = nil
            }
            try ctx.run.updateRender(ctx.job.id, .failed, detail: rejection.localizedDescription)
            throw rejection
        } catch {
            try Task.checkCancellation()
            let recovered = try? await ctx.client.recoverPromptID(clientID: clientID)
            guard let foundID = recovered else {
                let uncertain = "Fitting exam pair #\(ctx.pair) (\(step)/\(ctx.stepCount)) submission is uncertain. "
                    + "Recover it in Compute before retrying."
                try? ctx.run.updateRender(ctx.job.id, .unknown, detail: uncertain)
                throw StudioError.message(uncertain)
            }
            promptID = foundID
        }
        try updateTakeSubmission(code: take.blindCode, exam: &exam, in: ctx.projectFolder) { $0.promptID = promptID }
        try await collectExamTake(code: take.blindCode, step: step, promptID: promptID, exam: &exam, ctx: ctx)
    }

    private func collectExamTake(
        code: String,
        step: Int,
        promptID: String,
        exam: inout FittingExam,
        ctx: PairExecutionContext
    ) async throws {
        try ctx.run.updateRender(
            ctx.job.id, .submitted, promptID: promptID,
            detail: "Rendering fitting exam pair #\(ctx.pair) (\(step)/\(ctx.stepCount))…"
        )
        while true {
            try Task.checkCancellation()
            let (result, _) = try await ctx.client.reportedHistory(
                promptID: promptID, outputNode: "71", keepStageOutputs: true, production: true
            )
            switch result {
            case .pending:
                try await Task.sleep(for: ctx.pollInterval)
            case let .stageOutput(files, _, _):
                guard let movie = files.first(where: { CockpitComfyClient.isMovie($0.filename) }) ?? files.first else {
                    let count = ctx.stepCount
                    throw StudioError
                        .message("ComfyUI returned no output for fitting exam pair #\(ctx.pair) (\(step)/\(count)).")
                }
                try await downloadExamTake(movie: movie, code: code, step: step, exam: &exam, ctx: ctx)
                return
            case let .completed(movie):
                try await downloadExamTake(movie: movie, code: code, step: step, exam: &exam, ctx: ctx)
                return
            case let .failed(reason), let .partial(_, reason, _):
                try updateTakeSubmission(code: code, exam: &exam, in: ctx.projectFolder) {
                    $0.clientID = nil
                    $0.promptID = nil
                    $0.submittedAt = nil
                }
                try ctx.run.updateRender(ctx.job.id, .failed, detail: reason)
                throw StudioError.message(reason)
            }
        }
    }

    private func downloadExamTake(
        movie: CockpitComfyMovie,
        code: String,
        step: Int,
        exam: inout FittingExam,
        ctx: PairExecutionContext
    ) async throws {
        try ctx.run.updateRender(
            ctx.job.id, .collecting,
            detail: "Saving fitting exam pair #\(ctx.pair) (\(step)/\(ctx.stepCount))…"
        )
        let ext = (movie.filename as NSString).pathExtension.lowercased()
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("fitting-\(UUID().uuidString).\(ext.isEmpty ? "mp4" : ext)")
        defer { try? FileManager.default.removeItem(at: temp) }
        try await ctx.client.download(movie, to: temp)
        try await exam.importOutput(forCode: code, from: temp, in: ctx.projectFolder)
        try updateTakeSubmission(code: code, exam: &exam, in: ctx.projectFolder) {
            $0.clientID = nil
            $0.promptID = nil
            $0.submittedAt = nil
        }
    }

    private func stagePairInputs(
        exam: FittingExam,
        transfer: FittingExam.Transfer,
        approvedTakes: [FittingExam.PlannedTake],
        jobID: UUID,
        rental: CockpitPodRental,
        client: CockpitComfyClient,
        projectFolder: URL
    ) async throws -> StagedExamInputs {
        let checkpointURL = try verifiedFittingCheckpointURL(for: exam, in: projectFolder)
        let refs = try verifiedExamReferences(for: transfer, in: projectFolder)
        let personStaged = try await client.uploadInput(refs.person, digest: transfer.personReference.sha256)
        let secondStaged = try await client.uploadInput(refs.secondary, digest: transfer.secondaryReference.sha256)
        let needsAdapter = approvedTakes.contains {
            $0.recordedOutput == nil && $0.arm == .on
        }
        let adapterStaged: String? = if needsAdapter {
            try await stageFittingAdapter(
                checkpointURL: checkpointURL, exam: exam, jobID: jobID, rental: rental, client: client
            )
        } else {
            nil
        }
        return StagedExamInputs(personStaged: personStaged, secondStaged: secondStaged, adapterStaged: adapterStaged)
    }

    private func updateTakeSubmission(
        code: String,
        exam: inout FittingExam,
        in projectFolder: URL,
        mutate: (inout FittingExam.PlannedTake) -> Void
    ) throws {
        guard let loc = exam.takeLocation(forCode: code) else { return }
        mutate(&exam.transfers[loc.transferIndex].takes[loc.takeIndex])
        try exam.save(in: projectFolder)
    }

    private func clearSubmissionMetadata(
        for takes: [FittingExam.PlannedTake], exam: inout FittingExam, in projectFolder: URL
    ) {
        var changed = false
        for take in takes where take.hasPendingSubmission {
            if let loc = exam.takeLocation(forCode: take.blindCode) {
                exam.transfers[loc.transferIndex].takes[loc.takeIndex].clientID = nil
                exam.transfers[loc.transferIndex].takes[loc.takeIndex].promptID = nil
                exam.transfers[loc.transferIndex].takes[loc.takeIndex].submittedAt = nil
                changed = true
            }
        }
        if changed { try? exam.save(in: projectFolder) }
    }

    private func hasAnyPendingTake(
        _ takes: [FittingExam.PlannedTake], in exam: FittingExam, projectFolder: URL
    ) -> Bool {
        takes.contains {
            guard !exam.isOutputVerified(forCode: $0.blindCode, in: projectFolder),
                  let current = exam.take(forCode: $0.blindCode) else { return false }
            return current.hasPendingSubmission
        }
    }

    private func fittingCockpitRun(in projectFolder: URL) -> H3CockpitRun {
        let run = H3CockpitRun(project: projectFolder, preferences: preferences)
        run.managedRental = compute.rental
        run.computeJobs = compute.jobs
        return run
    }

    private func verifiedFittingCheckpointURL(for exam: FittingExam, in projectFolder: URL) throws -> URL {
        guard let run = ProjectTrainingRecord.load(from: projectFolder).runs.first(where: { $0.runID == exam.runID })
        else {
            throw StudioError.message("Restore training run \(exam.runID) in this project before rendering.")
        }
        let verified = try LTXIdentityComparison.resolveVerifiedCheckpoint(
            run: run, relativePath: exam.checkpointPath, modelLabel: "fitting"
        )
        guard verified.sha256 == exam.checkpointDigest, let savedFolder = run.localSavedFolder,
              let url = ReferenceAssetPaths.confinedURL(
                  relativePath: exam.checkpointPath,
                  in: URL(fileURLWithPath: savedFolder).standardizedFileURL,
                  requireExisting: true
              ) else {
            throw StudioError.message("The saved fitting checkpoint changed after this exam was planned.")
        }
        return url
    }

    private func verifiedExamReferences(
        for transfer: FittingExam.Transfer, in projectFolder: URL
    ) throws -> (person: URL, secondary: URL) {
        guard let person = ReferenceAssetPaths.confinedURL(
            relativePath: transfer.personReference.relativePath, in: projectFolder, requireExisting: true
        ), try RunArtifacts.sha256(of: person) == transfer.personReference.sha256 else {
            throw StudioError.message("Restore the retained person reference photo before rendering.")
        }
        guard let secondary = ReferenceAssetPaths.confinedURL(
            relativePath: transfer.secondaryReference.relativePath, in: projectFolder, requireExisting: true
        ), try RunArtifacts.sha256(of: secondary) == transfer.secondaryReference.sha256 else {
            throw StudioError.message("Restore the retained outfit/prop reference photo before rendering.")
        }
        return (person, secondary)
    }

    private func stageFittingAdapter(
        checkpointURL: URL,
        exam: FittingExam,
        jobID: UUID,
        rental: CockpitPodRental,
        client: CockpitComfyClient
    ) async throws -> String {
        let input = TakeInput(
            role: "adapter", slot: "fitting-adapter", sourceID: exam.runID,
            strength: exam.adapterStrength, socket: CockpitLoRAValues.rows,
            digest: exam.checkpointDigest, retainedPath: exam.checkpointPath, checkpointVerified: true
        )
        let name = try await rental.installTakeInput(input, file: checkpointURL, takeID: jobID)
        let inventory = try await client.installedChoices(classes: ["MMH3References"])
        guard inventory.loras.contains(name) else {
            throw StudioError.message("H3 ComfyUI did not list the staged local fitting adapter.")
        }
        return name
    }

    private func buildStagedExamGraph(
        take: FittingExam.PlannedTake,
        personStaged: String,
        secondStaged: String,
        stagedAdapter: String?,
        adapterStrength: Double
    ) throws -> JSONObject {
        var draft = try H3CockpitGraph.Draft(take.ref2vaRequest.decodedGraph())
        draft.set("92", "image", .string(personStaged))
        draft.set("94", "image", .string(secondStaged))
        let rows: [JSONValue] = if let stagedAdapter {
            [.object([
                "name": .string(stagedAdapter), "active": .bool(true),
                "strength": .double(adapterStrength), "clipStrength": .double(adapterStrength),
            ])]
        } else {
            []
        }
        let pair = try CockpitLoRAValues.couple(
            at: CockpitLoRAValues.rows, value: .array(rows), previous: draft.value(CockpitLoRAValues.rows)
        )
        for (socket, value) in pair {
            draft.set(socket, value)
        }
        let validated = try H3CockpitGraph.validatedRender(draft.nodes)
        try H3CockpitGraph.checkStockSampling(in: validated)
        return validated
    }
}
