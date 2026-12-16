import ConceptCore
import Foundation

private struct StagedExamInputs {
    let personStaged: String
    let secondStaged: String
    let adapterStaged: String?
}

private struct PairExecutionContext {
    let pair: Int
    let transfer: FittingExam.Transfer
    let takes: [FittingExam.PlannedTake]
    let job: ComputeJob
    let quote: ProductionOperationQuote
    let leaseID: String
    let endpoint: URL
    let client: CockpitComfyClient
    let run: H3CockpitRun
    let projectFolder: URL
    let pollInterval: Duration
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

    /// Quotes, validates, and queues one matched off/on pair of a saved fitting exam on the approved
    /// managed H3 ComfyUI render pod (local checkpoint + paired reference photos, zero Hub publication).
    @discardableResult
    func queueFittingExamPair(
        examID: UUID,
        pair: Int,
        in projectFolder: URL,
        quote: ProductionOperationQuote,
        session: URLSession = .shared,
        pollInterval: Duration = .seconds(2)
    ) async throws -> ComputeJob {
        let jobs = compute.jobs
        guard !demoMode, compute.store.failure == nil,
              !jobs.records.contains(where: { $0.state.occupiesGPU || $0.state == .waiting }),
              quote == ProductionOperationQuote(rental: compute.rental) else {
            throw StudioError.message(
                "Approve an H3 render pod in Compute and finish active jobs, then review the quote again."
            )
        }
        let stateFile = try FittingExam.stateFileURL(examID: examID, in: projectFolder)
        let exam = try FittingExam.load(from: stateFile)
        guard exam.revealedAt == nil else {
            throw StudioError.message("This fitting exam is already revealed and locked.")
        }
        try exam.verifyControlAlignment()
        guard let pairRecord = exam.blindPairs.first(where: { $0.pair == pair }) else {
            throw StudioError.message("Fitting exam pair #\(pair) could not be found.")
        }
        guard !exam.pairHasPendingSubmission(pairRecord, in: projectFolder) else {
            throw StudioError.message(
                "Pair #\(pair) has a pending or uncertain GPU submission. Recover it in Compute before queueing again."
            )
        }
        let (transfer, takes) = try exam.pairTakes(for: pair)
        let pending = takes.filter { !exam.isOutputVerified(forCode: $0.blindCode, in: projectFolder) }
        guard !pending.isEmpty else {
            throw StudioError.message("Both outputs for pair #\(pair) are already recorded and verified.")
        }
        _ = try verifiedFittingCheckpointURL(for: exam, in: projectFolder)
        _ = try verifiedExamReferences(for: transfer, in: projectFolder)
        for take in pending {
            try H3CockpitGraph.checkStockSampling(in: take.ref2vaRequest.decodedGraph())
        }
        var job = ComputeJob(kind: .render, origin: projectFolder)
        job.request = .fittingExamPair(examID: examID, pair: pair, quote: quote)
        job.budget = quote.budget
        job.operationTitle = "Fitting exam pair \(pair) (\(pending.count) Ref2VA take\(pending.count == 1 ? "" : "s"))"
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
        guard case let .fittingExamPair(examID, pair, quote) = job.request else {
            throw StudioError.message("Restore the fitting exam job request.")
        }
        let rental = compute.rental
        guard !demoMode, let lease = rental.renderLease,
              quote == ProductionOperationQuote(rental: rental), job.budget == quote.budget else {
            try compute.jobs.cancelWaiting(job.id)
            throw StudioError.message("The approved H3 render pod or price changed. Review the pair quote again.")
        }
        let run = fittingCockpitRun(in: projectFolder)
        let stateFile = try FittingExam.stateFileURL(examID: examID, in: projectFolder)
        var exam = try FittingExam.load(from: stateFile)
        try exam.verifyControlAlignment()
        let (transfer, takes) = try exam.pairTakes(for: pair)
        guard !takes.contains(where: {
            !exam.isOutputVerified(forCode: $0.blindCode, in: projectFolder) && $0.hasPendingSubmission
        }) else {
            throw StudioError.message("Pair #\(pair) already has a pending submission. Recover it in Compute.")
        }
        try run.admitRender(job.id, at: lease.endpoint, totalCeiling: quote.budget)
        let client: CockpitComfyClient
        let staged: StagedExamInputs
        // Only pre-POST preparation may failUnsubmittedRender; once any take persists clientID/.unknown,
        // submission errors must preserve uncertain/submitted state so recovery never pays twice.
        do {
            try await run.prepareRender(job.id, at: lease.endpoint)
            client = try CockpitComfyClient(baseURL: lease.endpoint, session: session)
            staged = try await stagePairInputs(
                exam: exam, transfer: transfer, takes: takes,
                jobID: job.id, rental: rental, client: client, projectFolder: projectFolder
            )
            guard quote == ProductionOperationQuote(rental: rental),
                  compute.jobs.permitsDispatch(lease.id, nil) else {
                throw StudioError.message("The approved H3 render lease changed during staging.")
            }
        } catch {
            try run.failUnsubmittedRender(job.id, error: error)
            throw error
        }
        let ctx = PairExecutionContext(
            pair: pair, transfer: transfer, takes: takes, job: job, quote: quote,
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
        guard case let .fittingExamPair(examID, pair, quote) = job.request else {
            throw StudioError.message("Restore the fitting exam job request.")
        }
        let stateFile = try FittingExam.stateFileURL(examID: examID, in: projectFolder)
        var exam = try FittingExam.load(from: stateFile)
        let (transfer, takes) = try exam.pairTakes(for: pair)
        if takes.allSatisfy({ exam.isOutputVerified(forCode: $0.blindCode, in: projectFolder) }) {
            clearSubmissionMetadata(for: takes, exam: &exam, in: projectFolder)
            try compute.jobs.update(job.id, state: .done, detail: "Pair #\(pair) outputs are already saved.")
            return
        }
        if try compute.jobs.recoverPreparation(job, ifUnsubmitted: {
            guard takes.allSatisfy({ !$0.hasPendingSubmission }), job.remoteID == nil else { return false }
            return true
        }) { return }
        guard let lease = compute.rental.renderLease, job.podID == lease.id,
              quote.podID == lease.id, quote.lease == lease.controlNonce,
              quote.combinedStart == (lease.controlNonce == nil
                  ? lease.start.timeIntervalSinceReferenceDate : nil) else {
            throw StudioError.message("Restore the original H3 pod to collect fitting exam pair #\(pair).")
        }
        let client = try CockpitComfyClient(baseURL: lease.endpoint, session: session)
        let run = fittingCockpitRun(in: projectFolder)
        let ctx = PairExecutionContext(
            pair: pair, transfer: transfer, takes: takes, job: job, quote: quote,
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
        for (offset, initial) in ctx.takes.enumerated() {
            let step = offset + 1
            let take = exam.take(forCode: initial.blindCode) ?? initial
            if exam.isOutputVerified(forCode: take.blindCode, in: ctx.projectFolder) {
                clearSubmissionMetadata(for: [take], exam: &exam, in: ctx.projectFolder)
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
                guard ctx.quote == ProductionOperationQuote(rental: compute.rental),
                      compute.jobs.permitsDispatch(ctx.leaseID, nil) else {
                    throw StudioError.message("The approved H3 render pod or price changed before submitting.")
                }
                if let existing = staged {
                    readyStage = existing
                } else {
                    readyStage = try await stagePairInputs(
                        exam: exam, transfer: ctx.transfer, takes: ctx.takes,
                        jobID: ctx.job.id, rental: compute.rental, client: ctx.client,
                        projectFolder: ctx.projectFolder
                    )
                    staged = readyStage
                }
                try await ctx.run.approveRender(ctx.job.id, at: ctx.endpoint)
            } catch {
                if !hasAnyPendingTake(ctx.takes, in: exam, projectFolder: ctx.projectFolder) {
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
        try compute.jobs.update(ctx.job.id, state: .done, detail: "Pair #\(ctx.pair) saved into blind fitting exam.")
        message = "Pair #\(ctx.pair) saved into blind fitting exam."
    }

    private func reconcileUncertainTake(
        take: FittingExam.PlannedTake,
        step: Int,
        exam: inout FittingExam,
        ctx: PairExecutionContext
    ) async throws -> String {
        let uncertainDetail = "Fitting exam pair #\(ctx.pair) (\(step)/2) submission is uncertain. "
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
            detail: "Confirming fitting exam pair #\(ctx.pair) (\(step)/2)."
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
                let uncertain = "Fitting exam pair #\(ctx.pair) (\(step)/2) submission is uncertain. "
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
            detail: "Rendering fitting exam pair #\(ctx.pair) (\(step)/2)…"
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
                    throw StudioError
                        .message("ComfyUI returned no output for fitting exam pair #\(ctx.pair) (\(step)/2).")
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
            detail: "Saving fitting exam pair #\(ctx.pair) (\(step)/2)…"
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
        takes: [FittingExam.PlannedTake],
        jobID: UUID,
        rental: CockpitPodRental,
        client: CockpitComfyClient,
        projectFolder: URL
    ) async throws -> StagedExamInputs {
        let checkpointURL = try verifiedFittingCheckpointURL(for: exam, in: projectFolder)
        let refs = try verifiedExamReferences(for: transfer, in: projectFolder)
        let personStaged = try await client.uploadInput(refs.person, digest: transfer.personReference.sha256)
        let secondStaged = try await client.uploadInput(refs.secondary, digest: transfer.secondaryReference.sha256)
        let needsAdapter = takes.contains {
            !exam.isOutputVerified(forCode: $0.blindCode, in: projectFolder) && $0.arm == .on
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
