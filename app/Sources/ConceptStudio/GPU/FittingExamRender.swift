import ConceptCore
import Foundation

extension FittingExam {
    /// Explicit, blind-preserving review of the matched off/on Ref2VA requests and GPU quote for one pair.
    /// Never discloses which blind code (`leftCode` vs `rightCode`) carries the adapter.
    struct PairRenderReview: Equatable, Identifiable, Sendable {
        var id: String {
            "\(examID.uuidString)-\(pair)"
        }

        let examID: UUID
        let pair: Int
        let leftCode: String
        let rightCode: String
        let seed: Int
        let frames: Int
        let checkpointModel: String
        let checkpointPath: String
        let checkpointDigest: String
        let adapterStrength: Double
        let orderedRoles: [String]
        let orderedReferencePaths: [String]
        let referenceSections: String
        let prompt: String
        let targetExcludedFromModel: Bool
        let pendingTakeCount: Int
        let quote: ProductionOperationQuote?
        let offRequestSummary: String
        let onRequestSummary: String
    }

    static func stateFileURL(examID: UUID, in projectFolder: URL) throws -> URL {
        let relative = "results/\(folderName)/\(examID.uuidString)/exam-state.json"
        guard let url = ReferenceAssetPaths.confinedURL(
            relativePath: relative, in: projectFolder, requireExisting: false
        ) else {
            throw StudioError.message("Invalid fitting exam path.")
        }
        return url
    }

    func pairTakes(for pairNumber: Int) throws -> (transfer: Transfer, takes: [PlannedTake]) {
        guard let pair = blindPairs.first(where: { $0.pair == pairNumber }),
              let leftLoc = takeLocation(forCode: pair.left),
              let rightLoc = takeLocation(forCode: pair.right),
              leftLoc.transferIndex == rightLoc.transferIndex else {
            throw StudioError.message("Fitting exam pair #\(pairNumber) could not be found.")
        }
        let transfer = transfers[leftLoc.transferIndex]
        let matched = [transfer.takes[leftLoc.takeIndex], transfer.takes[rightLoc.takeIndex]]
            .sorted { $0.arm == .off && $1.arm == .on }
        guard matched.count == 2, matched[0].arm == .off, matched[1].arm == .on else {
            throw StudioError.message("Pair #\(pairNumber) does not have matched off and on Ref2VA takes.")
        }
        return (transfer, matched)
    }

    func renderReview(
        for pairNumber: Int,
        in projectFolder: URL,
        quote: ProductionOperationQuote?
    ) throws -> PairRenderReview {
        try verifyControlAlignment()
        guard let pair = blindPairs.first(where: { $0.pair == pairNumber }) else {
            throw StudioError.message("Fitting exam pair #\(pairNumber) could not be found.")
        }
        let (_, takes) = try pairTakes(for: pairNumber)
        let off = takes[0]
        let on = takes[1]
        let pending = takes.count(where: { !isOutputVerified(forCode: $0.blindCode, in: projectFolder) })
        let offSummary = "Ref2VA base (\(off.ref2vaRequest.checkpointModel)), node 155 LoRA off, "
            + "seed \(off.seed), \(off.ref2vaRequest.frames) frames, "
            + "picture_1=\(off.ref2vaRequest.orderedRoles.first ?? "character"), "
            + "picture_2=\(off.ref2vaRequest.orderedRoles.last ?? "outfit")."
        let onSummary = "Ref2VA + local fitting checkpoint (\(checkpointPath) @ "
            + "\(String(format: "%.2f", adapterStrength))), seed \(on.seed), \(on.ref2vaRequest.frames) frames, "
            + "identical references, prompt and schedule."
        return PairRenderReview(
            examID: id,
            pair: pairNumber,
            leftCode: pair.left,
            rightCode: pair.right,
            seed: off.seed,
            frames: off.ref2vaRequest.frames,
            checkpointModel: off.ref2vaRequest.checkpointModel,
            checkpointPath: checkpointPath,
            checkpointDigest: checkpointDigest,
            adapterStrength: adapterStrength,
            orderedRoles: off.ref2vaRequest.orderedRoles,
            orderedReferencePaths: off.ref2vaRequest.orderedReferencePaths,
            referenceSections: off.ref2vaRequest.referenceSections,
            prompt: off.ref2vaRequest.prompt,
            targetExcludedFromModel: off.ref2vaRequest.targetExcludedFromModel
                && on.ref2vaRequest.targetExcludedFromModel,
            pendingTakeCount: pending,
            quote: quote,
            offRequestSummary: offSummary,
            onRequestSummary: onSummary
        )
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
        let checkpointURL = try verifiedFittingCheckpointURL(for: exam, in: projectFolder)
        let refs = try verifiedExamReferences(for: transfer, in: projectFolder)
        try run.admitRender(job.id, at: lease.endpoint, totalCeiling: quote.budget)
        let client: CockpitComfyClient
        do {
            try await run.prepareRender(job.id, at: lease.endpoint)
            client = try CockpitComfyClient(baseURL: lease.endpoint, session: session)
            let personStaged = try await client.uploadInput(refs.person, digest: transfer.personReference.sha256)
            let secondStaged = try await client.uploadInput(refs.secondary, digest: transfer.secondaryReference.sha256)
            var stagedAdapter: String?
            for take in takes {
                if exam.isOutputVerified(forCode: take.blindCode, in: projectFolder) { continue }
                try await run.approveRender(job.id, at: lease.endpoint)
                if take.arm == .on, stagedAdapter == nil {
                    stagedAdapter = try await stageFittingAdapter(
                        checkpointURL: checkpointURL, exam: exam, jobID: job.id, rental: rental, client: client
                    )
                    try await run.approveRender(job.id, at: lease.endpoint)
                }
                guard quote == ProductionOperationQuote(rental: rental),
                      compute.jobs.permitsDispatch(lease.id, nil) else {
                    throw StudioError.message("The approved H3 render lease changed during staging.")
                }
                let graph = try buildStagedExamGraph(
                    take: take,
                    personStaged: personStaged,
                    secondStaged: secondStaged,
                    stagedAdapter: take.arm == .on ? stagedAdapter : nil,
                    adapterStrength: exam.adapterStrength
                )
                try await executeExamTake(
                    take: take, graph: graph, exam: &exam, projectFolder: projectFolder,
                    job: job, client: client, run: run, pollInterval: pollInterval
                )
            }
            try compute.jobs.update(job.id, state: .done, detail: "Pair #\(pair) saved into blind fitting exam.")
            message = "Pair #\(pair) saved into blind fitting exam."
        } catch {
            try run.failUnsubmittedRender(job.id, error: error)
            throw error
        }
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
        let (_, takes) = try exam.pairTakes(for: pair)
        if takes.allSatisfy({ exam.isOutputVerified(forCode: $0.blindCode, in: projectFolder) }) {
            try compute.jobs.update(job.id, state: .done, detail: "Pair #\(pair) outputs are already saved.")
            return
        }
        if try compute.jobs.recoverPreparation(job, ifUnsubmitted: {
            guard takes.allSatisfy({ $0.promptID == nil }), job.remoteID == nil else { return false }
            for take in takes {
                if let loc = exam.takeLocation(forCode: take.blindCode) {
                    exam.transfers[loc.transferIndex].takes[loc.takeIndex].submittedAt = nil
                }
            }
            try exam.save(in: projectFolder)
            return true
        }) { return }
        guard let lease = compute.rental.renderLease, job.podID == lease.id,
              quote.podID == lease.id, quote.lease == lease.controlNonce else {
            throw StudioError.message("Restore the original H3 pod to collect fitting exam pair #\(pair).")
        }
        let client = try CockpitComfyClient(baseURL: lease.endpoint, session: session)
        let run = fittingCockpitRun(in: projectFolder)
        for take in takes where !exam.isOutputVerified(forCode: take.blindCode, in: projectFolder) {
            guard let promptID = take.promptID else {
                throw StudioError.message("Pair #\(pair) has an unsubmitted take; retry after checking Compute.")
            }
            try await collectExamTake(
                code: take.blindCode, promptID: promptID, exam: &exam,
                projectFolder: projectFolder, job: job, client: client, run: run, pollInterval: pollInterval
            )
        }
        try compute.jobs.update(job.id, state: .done, detail: "Pair #\(pair) collected into blind fitting exam.")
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

    private func executeExamTake(
        take: FittingExam.PlannedTake,
        graph: JSONObject,
        exam: inout FittingExam,
        projectFolder: URL,
        job: ComputeJob,
        client: CockpitComfyClient,
        run: H3CockpitRun,
        pollInterval: Duration
    ) async throws {
        let examDir = try exam.storageDirectory(in: projectFolder)
        let clientID = UUID()
        try AtomicFile.write(
            CockpitComfyClient.body(graph: graph, clientID: clientID),
            to: examDir.appendingPathComponent("submitted-\(take.blindCode).json")
        )
        if let loc = exam.takeLocation(forCode: take.blindCode) {
            exam.transfers[loc.transferIndex].takes[loc.takeIndex].submittedAt = Date()
            try exam.save(in: projectFolder)
        }
        try run.updateRender(job.id, .unknown, detail: "Submitting blind take \(take.blindCode).")
        let promptID: String
        do {
            promptID = try await client.submit(graph: graph, clientID: clientID).id
        } catch let error as CockpitPromptRejection {
            try run.updateRender(job.id, .failed, detail: error.localizedDescription)
            throw error
        } catch {
            try Task.checkCancellation()
            guard let recovered = try await client.recoverPromptID(clientID: clientID) else {
                throw StudioError.message("Submission of \(take.blindCode) is uncertain. Check Compute.")
            }
            promptID = recovered
        }
        if let loc = exam.takeLocation(forCode: take.blindCode) {
            exam.transfers[loc.transferIndex].takes[loc.takeIndex].promptID = promptID
            try exam.save(in: projectFolder)
        }
        try await collectExamTake(
            code: take.blindCode, promptID: promptID, exam: &exam,
            projectFolder: projectFolder, job: job, client: client, run: run, pollInterval: pollInterval
        )
    }

    private func collectExamTake(
        code: String,
        promptID: String,
        exam: inout FittingExam,
        projectFolder: URL,
        job: ComputeJob,
        client: CockpitComfyClient,
        run: H3CockpitRun,
        pollInterval: Duration
    ) async throws {
        try run.updateRender(job.id, .submitted, promptID: promptID, detail: "Rendering blind take \(code)…")
        while true {
            try Task.checkCancellation()
            let (result, _) = try await client.reportedHistory(
                promptID: promptID, outputNode: "71", keepStageOutputs: true, production: true
            )
            switch result {
            case .pending:
                try await Task.sleep(for: pollInterval)
            case let .stageOutput(files, _, _):
                guard let movie = files.first(where: { CockpitComfyClient.isMovie($0.filename) }) ?? files.first else {
                    throw StudioError.message("ComfyUI returned no output for blind take \(code).")
                }
                try await downloadExamTake(
                    movie: movie, code: code, exam: &exam, projectFolder: projectFolder,
                    job: job, client: client, run: run
                )
                return
            case let .completed(movie):
                try await downloadExamTake(
                    movie: movie, code: code, exam: &exam, projectFolder: projectFolder,
                    job: job, client: client, run: run
                )
                return
            case let .failed(reason), let .partial(_, reason, _):
                try run.updateRender(job.id, .failed, detail: reason)
                throw StudioError.message(reason)
            }
        }
    }

    private func downloadExamTake(
        movie: CockpitComfyMovie,
        code: String,
        exam: inout FittingExam,
        projectFolder: URL,
        job: ComputeJob,
        client: CockpitComfyClient,
        run: H3CockpitRun
    ) async throws {
        try run.updateRender(job.id, .collecting, detail: "Saving blind output \(code)…")
        let ext = (movie.filename as NSString).pathExtension.lowercased()
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("fitting-\(UUID().uuidString).\(ext.isEmpty ? "mp4" : ext)")
        defer { try? FileManager.default.removeItem(at: temp) }
        try await client.download(movie, to: temp)
        try await exam.importOutput(forCode: code, from: temp, in: projectFolder)
        if let loc = exam.takeLocation(forCode: code) {
            exam.transfers[loc.transferIndex].takes[loc.takeIndex].promptID = nil
            exam.transfers[loc.transferIndex].takes[loc.takeIndex].submittedAt = nil
        }
        try exam.save(in: projectFolder)
    }
}
