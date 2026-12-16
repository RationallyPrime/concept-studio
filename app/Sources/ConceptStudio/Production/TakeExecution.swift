import ConceptCore
import Foundation

/// Each call runs in the session's own cancellable task. The receipt, not the current Shot draft,
/// owns every byte and identity needed to resume an uncertain submit or a partial collection.
@MainActor
struct TakeRenderer {
    let project: ProductionProject
    let sceneID: String
    let endpoint: URL
    let jobs: ComputeJobList
    let client: CockpitComfyClient
    let compute: ComputeService?
    let telemetry: StudioTelemetry

    init(
        project: ProductionProject,
        sceneID: String,
        endpoint: URL,
        jobs: ComputeJobList,
        compute: ComputeService? = nil,
        session: URLSession = .shared, telemetry: StudioTelemetry = .shared
    ) throws {
        self.project = project
        self.sceneID = sceneID
        self.endpoint = endpoint
        self.jobs = jobs
        self.compute = compute
        self.telemetry = telemetry
        client = try CockpitComfyClient(baseURL: endpoint, session: session)
    }

    func submit(_ original: TakeRecord, rental: CockpitPodRental?, approve: () async throws -> Void) async throws {
        var take = try project.attempt(original, sceneID: sceneID)
        guard take.execution.state == .waiting, take.execution.submittedAt == nil,
              let admission = jobs.records.first(where: { $0.id == take.id }), admission.state == .preparing else {
            throw StudioError.message("Check the existing attempt in Compute before submitting.")
        }
        let body: Data
        let trace = traceSubmit(take, admission: admission)
        do {
            try project.resolveFinishInput(&take, sceneID: sceneID)
            take.execution.state = .preparing
            take.execution.podID = admission.podID
            let lease = rental?.renderLease
            take.execution.hardware = lease?.gpuID
            take.execution.imageDigest = lease?.imageDigest
            take.execution.componentVersions = lease?.componentVersions
            take.execution.server = endpoint
            take.cost.approvedHourlyRate = lease?.rate
            take.cost.authorizedCeiling = admission.ceiling
            try project.saveTake(take, sceneID: sceneID)
            try take.requireQuotedLease(rental)
            if take.operationTitle != nil {
                guard let quote = take.cost.operationQuote, quote.podID == admission.podID,
                      let ceiling = admission.ceiling, ceiling <= quote.budget,
                      rental?.renderLease?.endpoint == endpoint, admission.externalEndpoint == nil else {
                    throw StudioError.message("Review this job’s pod and ceiling in Compute.")
                }
            }
            if take.operationTitle != nil || take.request.renderModel == .ltx25 || take.hasTimedGuide {
                try await client.checkProductionGraph(take)
            }
            try await approve()
            try Task.checkCancellation()
            let graph = try await stagedGraph(for: &take, rental: rental)
            take.request.graph = graph
            if take.inputs.contains(where: { $0.socket != nil }) {
                // Staging a large checkpoint can outlast the original guard heartbeat.
                try await approve()
            }
            guard jobs.records.first(where: { $0.id == take.id })?.state == .preparing,
                  jobs.permitsDispatch(admission.podID, admission.externalEndpoint) else {
                throw StudioError.message("The approved Compute job changed during staging.")
            }
            try take.requireQuotedLease(rental)
            if let rental {
                guard rental.readyForManagedRender(endpoint), rental.renderLease?.id == admission.podID else {
                    throw StudioError.message("The approved render lease changed during staging.")
                }
            }
            let url = try project.attemptFolder(take, sceneID: sceneID)
                .appendingPathComponent("submitted.json")
            try AtomicFile.write(CockpitComfyClient.body(graph: graph, clientID: take.id), to: url)
            body = try Data(contentsOf: url)
            take.request.submittedPath = try ComputeJobRequest.relative(url, within: project.directory)
            take.request.submittedDigest = try RunArtifacts.sha256(of: url)
            try Task.checkCancellation()
        } catch {
            DevTrace.shared.failure("take preparation", error, trace: trace)
            try finish(&take, failure: error.localizedDescription)
            throw error
        }
        take.execution.submittedAt = Date()
        take.execution.state = .unknown
        try project.saveTake(take, sceneID: sceneID)
        try jobs.update(take.id, state: .unknown, detail: "Waiting for ComfyUI to confirm the submitted take.")
        let submission: CockpitSubmission
        do { submission = try await client.submit(body: body) } catch let rejected as CockpitPromptRejection {
            DevTrace.shared.failure("ComfyUI rejected the take", rejected, trace: trace)
            try finish(&take, failure: rejected.localizedDescription)
            throw rejected
        } catch {
            try Task.checkCancellation()
            guard let recovered = try await client.recoverPromptID(clientID: take.id) else {
                throw StudioError.message("Submission is uncertain. Check this take in Compute on its original pod.")
            }
            submission = CockpitSubmission(id: recovered, warning: nil)
        }
        try acknowledge(submission, take: &take)
        try await followTraced(&take, submission: submission, trace: trace)
    }

    private func traceSubmit(_ take: TakeRecord, admission: ComputeJob) -> String {
        let trace = take.id.uuidString
        DevTrace.shared.event("Take submit", trace: trace, [
            "take.id": trace, "pod.id": admission.podID, "comfy.url": endpoint.absoluteString,
            "ceiling_usd": admission.ceiling, "operation": take.operationTitle,
        ])
        return trace
    }

    private func followTraced(_ take: inout TakeRecord, submission: CockpitSubmission, trace: String) async throws {
        DevTrace.shared.event("Take queued", trace: trace, ["prompt.id": submission.id, "warning": submission.warning])
        do { try await follow(&take) } catch {
            DevTrace.shared.failure("take run", error, trace: trace)
            throw error
        }
        DevTrace.shared.event("Take finished", trace: trace, [
            "state": take.execution.state.rawValue, "failure": take.execution.failure,
        ])
    }

    private func acknowledge(_ submission: CockpitSubmission, take: inout TakeRecord) throws {
        take.execution.promptID = submission.id
        take.execution.warning = submission.warning
        take.execution.state = .submitted
        try project.saveTake(take, sceneID: sceneID)
        telemetry.record(.renderSubmitted(route: take.telemetryRoute))
        try jobs.update(take.id, state: .submitted, remoteID: submission.id)
    }

    func resume(_ original: TakeRecord) async throws {
        var take = try project.attempt(original, sceneID: sceneID)
        guard take.execution.server == endpoint, take.execution.submittedAt != nil else {
            throw StudioError.message("Check the take on its original ComfyUI server.")
        }
        if [.done, .failed].contains(take.execution.state) {
            try jobs.update(take.id, state: take.execution.state, detail: take.execution.failure ?? "")
            return
        }
        if let files = take.execution.remoteOutputs {
            let reason = take.execution.failure
            try await collect(&take, files: files, failure: reason)
            return
        }
        if take.execution.promptID == nil {
            guard let id = try await client.recoverPromptID(clientID: take.id) else {
                throw StudioError.message("The original take is absent from queue and history. Its status is unknown.")
            }
            try acknowledge(CockpitSubmission(id: id, warning: nil), take: &take)
        }
        try await follow(&take)
    }

    private func follow(_ take: inout TakeRecord) async throws {
        guard let id = take.execution.promptID else { throw CancellationError() }
        while true {
            try Task.checkCancellation()
            let result: CockpitComfyHistory
            let history: JSONObject?
            do {
                (result, history) = try await client.reportedHistory(
                    promptID: id, outputNode: take.request.stage.outputNodeID, keepStageOutputs: true, production: true
                )
            } catch is MissingSubmittedTake
                where jobs.records.first(where: { $0.id == take.id })?.stopRequested == true {
                // Removing a pending prompt creates no history on the server.
                try finish(&take, failure: TakeExecution.StopReason.stopped.rawValue)
                return
            }
            if let history { take.execution.readHistory(history, outputNode: take.request.stage.outputNodeID) }
            switch result {
            case .pending:
                if take.execution.state != .running,
                   jobs.records.first(where: { $0.id == take.id })?.state == .running {
                    take.execution.state = .running
                    try project.saveTake(take, sceneID: sceneID)
                }
                try await Task.sleep(for: .seconds(3))
            case let .failed(reason):
                try finish(&take, failure: reason)
                return
            case let .partial(files, reason, run):
                take.execution.runNumber = run
                try await collect(&take, files: files, failure: reason)
                return
            case let .stageOutput(files, message, run):
                take.execution.report = message.isEmpty ? nil : message
                take.execution.runNumber = run
                var outputs = files
                if run != nil, take.request.stage == .generateOnly,
                   let movie = files.first, CockpitComfyClient.isMovie(movie.filename) {
                    // H3 Generate writes the clip manifest and actual prompt text beside its movie
                    // before publishing the run number in mmh3_run.
                    for name in ["manifest.json", "prompts.txt"] {
                        let report = CockpitComfyMovie(filename: name, subfolder: movie.subfolder, type: "output")
                        if !outputs.contains(report) { outputs.append(report) }
                    }
                }
                try await collect(&take, files: outputs, failure: nil)
                return
            case let .completed(movie):
                try await collect(&take, files: [movie], failure: nil)
                return
            }
        }
    }

    func finish(_ take: inout TakeRecord, failure: String?) throws {
        take.execution.failure = failure
        take.execution.state = failure == nil ? .done : .failed
        if take.execution.observedCompletionAt != nil { take.execution.deliveredAt = Date() }
        if take.execution.imageDigest != nil {
            if let spend = combinedSpend(for: take),
               let baseline = jobs.records.first(where: { $0.id == take.id })?.baseline {
                take.cost.gpuCost = max(0, spend - baseline)
                take.cost.basis = "Estimated lease spend from preparation through delivery, including service changes."
            } else {
                take.cost.gpuCost = nil
                take.cost.basis = "The full charged interval could not be verified. See the lease spend in Compute."
            }
        } else if let start = take.execution.remoteStartedAt, let end = take.execution.remoteFinishedAt, end >= start,
                  let rate = take.cost.approvedHourlyRate {
            take.cost.gpuCost = end.timeIntervalSince(start) * rate / 3600
            take.cost.basis = "Estimated from ComfyUI execution timestamps and the approved hourly rate."
        }
        try project.saveTake(take, sceneID: sceneID)
        if let submitted = take.execution.submittedAt {
            telemetry.record(.renderEnded(
                route: take.telemetryRoute, outcome: failure == nil ? .succeeded : .failed,
                seconds: (take.execution.observedCompletionAt ?? Date()).timeIntervalSince(submitted)
            ))
        }
        try jobs.update(
            take.id,
            state: take.execution.state,
            detail: failure ?? project.savedTakeNotice(
                take, sceneID: sceneID, otherwise: "Take saved in the project."
            ),
            executionCost: take.cost.gpuCost
        )
    }

    private func combinedSpend(for take: TakeRecord) -> Double? {
        compute?.gpu.observedProductionSpend(for: jobs.records.first { $0.id == take.id })
    }

    private func download(_ file: CockpitComfyMovie, for take: TakeRecord, to destination: URL) async throws {
        guard let digest = take.execution.imageDigest, let compute else {
            return try await client.download(file, to: destination)
        }
        let gpu = compute.gpu
        guard let id = take.execution.podID, gpu.pod?.id == id, gpu.hasRunningPod, gpu.verifiedPodOnCurrentAccount,
              gpu.verifiedPodImage?.components(separatedBy: "@").last == digest,
              let agent = gpu.agent as? PodAgentClient else {
            throw StudioError.message("Restore this take’s original GPU and disk to collect its files.")
        }
        let part = destination.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).download")
        defer { try? FileManager.default.removeItem(at: part) }
        try await agent.downloadComfyOutput(file, to: part)
        try Task.checkCancellation()
        guard gpu.pod?.id == id, gpu.verifiedPodOnCurrentAccount,
              try (part.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) > 0 else {
            throw StudioError.message("Could not verify the output on this take’s original disk.")
        }
        try FileManager.default.moveItem(at: part, to: destination)
    }

    private func collect(_ take: inout TakeRecord, files: [CockpitComfyMovie], failure: String?) async throws {
        take.execution.remoteOutputs = files
        take.execution.state = .collecting
        take.execution.failure = failure
        if take.execution.observedCompletionAt == nil { take.execution.observedCompletionAt = Date() }
        try project.saveTake(take, sceneID: sceneID)
        try jobs.update(take.id, state: .collecting, detail: "Collecting the original take.")
        let folder = try project.attemptFolder(take, sceneID: sceneID)
            .appendingPathComponent("outputs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (index, file) in files.enumerated() {
            try Task.checkCancellation()
            let ext = URL(fileURLWithPath: file.filename).pathExtension.lowercased()
            let destination = folder.appendingPathComponent("\(index + 1)-\(file.filename)")
            if let existing = take.outputs.first(where: { $0.server == file }),
               FileManager.default.fileExists(atPath: destination.path),
               try RunArtifacts.sha256(of: destination) == existing.digest { continue }
            if FileManager.default.fileExists(atPath: destination.path),
               take.outputs.contains(where: { $0.server == file }) {
                // Replace a damaged local download only after the new download succeeds.
                let replacement = folder.appendingPathComponent(".\(UUID().uuidString).\(ext)")
                defer { try? FileManager.default.removeItem(at: replacement) }
                try await download(file, for: take, to: replacement)
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: replacement)
            } else if !FileManager.default.fileExists(atPath: destination.path) {
                try await download(file, for: take, to: destination)
            }
            let isMovie = CockpitComfyClient.isMovie(file.filename)
            let media = isMovie ? try? await TakeMedia.measure(destination) : nil
            try Task.checkCancellation()
            let role: TakeOutput.Role = if failure != nil {
                .partial
            } else if isMovie {
                index == 0 && media.map { take.accepts($0) } == true ? .playable : .movie
            } else if ["wav", "flac", "mp3"].contains(ext) {
                .audio
            } else if ["json", "txt"].contains(ext) {
                .report
            } else { .picture }
            let output = try TakeOutput(
                server: file, role: role, relativePath: ComputeJobRequest.relative(
                    destination,
                    within: project.directory
                ),
                format: ext, byteCount: destination.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0,
                digest: RunArtifacts.sha256(of: destination), downloadedAt: Date(), media: media
            )
            if file.filename == "manifest.json", take.execution.runNumber != nil,
               let movie = files.first?.filename {
                let clips = try JSONValue(parsing: Data(contentsOf: destination)).objectValue?["clips"]?.objectValue
                take.execution.resolvedClip = clips?.pairs.compactMap(\.value.objectValue)
                    .first { $0["video"]?.stringValue == movie }
            }
            take.outputs.removeAll { $0.server == file }
            take.outputs.append(output)
            try project.saveTake(take, sceneID: sceneID)
        }
        let missing: String = if take.request.renderModel == .ltx25 {
            "LTX-2.5 must deliver one movie with sound at the requested size, length and frame rate."
        } else {
            take.request.requiresContinuousMovie
                ? "The take did not deliver one continuous movie at the requested frame count and timing."
                : "The movie has no readable video frames."
        }
        let mismatch = take.operationTitle.map { $0 + " did not deliver the approved media dimensions and timing." }
        let reason = failure ?? (take.playableOutput == nil ? (mismatch ?? missing) : nil)
        try finish(&take, failure: reason)
    }
}
