import ConceptCore
import Foundation

struct ReportComparisonRequest {
    let group: TrainingReportGroup
    let promptIDs: [String]
    let styleReferences: JSONObject?
}

extension GPUWorkspace {
    func generateComparison(
        run: TrainingRun, checkpoint: RunFile, prompts: [String], seeds: [Int], inferenceSteps: Int? = nil,
        videoFrames: Int? = nil
    ) async {
        await perform {
            try await self.startComparison(
                run: run, checkpoint: checkpoint, prompts: prompts, seeds: seeds,
                inferenceSteps: inferenceSteps, videoFrames: videoFrames
            )
        }
    }

    func startComparison(
        run: TrainingRun, checkpoint: RunFile, prompts: [String], seeds: [Int], inferenceSteps: Int? = nil,
        videoFrames: Int? = nil, report: ReportComparisonRequest? = nil, allowPublishedFallback: Bool = true
    ) async throws {
        guard !demoMode else {
            throw StudioError.message("The demo has no trained weights. Generation uses a real checkpoint.")
        }
        guard let agent, hasRunningPod, projectFolder != nil, projectOwnsRun(run.runID) else {
            throw StudioError.message("Open this run's project and connect a suitable cloud GPU before generating.")
        }
        if let reason = run.generationUnsupportedReason(in: modelTable) {
            throw StudioError.message(reason)
        }
        let frames = report?.group.settings.frames ?? videoFrames ?? run.defaultGenerationFrames(in: modelTable)
        if let problem = Self.generationFramesError(run: run, frames: frames, table: modelTable) {
            throw StudioError.message(problem)
        }
        guard !prompts.isEmpty, !seeds.isEmpty, prompts.count <= 6, seeds.count <= 4,
              prompts.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                      && !$0.contains("--") }), seeds.allSatisfy({ $0 >= 0 && $0 <= Int(UInt32.max) }) else {
            throw StudioError.message("Enter 1–6 prompts and 1–4 seeds. Prompt '--' overrides are not supported.")
        }
        guard !resultNeedsSaving else {
            throw StudioError.message("Retrieve the pending outputs before generating another comparison.")
        }
        let services = try await requireServices(generationServices(run.trainer), from: agent)
        guard !services.contains(where: { $0.active && ($0.name.hasPrefix("trainer-")
                || $0.name.hasPrefix("generate-")) }) else {
            throw StudioError.message("Finish the active training or generation action first.")
        }
        let plan = try await agent.plan()
        if let row = run.modelRow(in: modelTable) {
            try await verifyGPUMemory(agent, gpus: plan.train?.gpus ?? [], row: row)
        }
        try await prepareCaptionServerForTraining(agent, plan: plan)
        let id = "generation-" + UUID().uuidString.prefix(12).lowercased()
        let defaults = run.generationDefaults(in: modelTable)
        let resolution = report?.group.settings.resolution ?? run.params["resolution"]?.intValue
            ?? run.params["resolution"]?.arrayValue?.compactMap(\.intValue).max() ?? 512
        var params: JSONObject = [
            "run_id": .string(id), "source_run_id": .string(run.runID),
            "checkpoint": .string(checkpoint.path), "prompts": .array(prompts.map(JSONValue.string)),
            "seeds": .array(seeds.map(JSONValue.int)), "width": .int(resolution), "height": .int(resolution),
            "inference_steps": .int(report?.group.settings.inferenceSteps ?? inferenceSteps ?? defaults.steps),
            "guidance_scale": .double(report?.group.settings.guidanceScale ?? defaults.guidanceScale),
            "num_frames": .int(run.generatesVideo(in: modelTable) ? frames : 1),
            "frame_rate": .double(Double(report?.group.settings.frameRate ?? run.generationFrameRate(in: modelTable))),
        ]
        if let source = try await portableComparisonSource(
            run, checkpoint: checkpoint, agent: agent, uploadID: id, allowPublishedFallback: allowPublishedFallback
        ) {
            params["source"] = .object(source)
        }
        if let references = report?.styleReferences { params["style_references"] = .object(references) }
        let startParams = try await paramsWithFreshHubToken(params, service: "generate-\(run.trainer)", agent: agent)
        generation = GeneratedComparison(
            runID: id, sourceRunID: run.runID, checkpoint: checkpoint.path, trainer: run.trainer,
            volumeID: currentVolumeID, startedAt: Date(), state: .generating,
            reportGroupID: report?.group.id, reportPromptIDs: report?.promptIDs,
            paramsJSON: JSONValue.object(params).pythonDumpsData()
        )
        lastActivity = Date()
        saveProjectRecord()
        persist()
        scheduleWatchdogSync()
        try await agent.start(
            "generate-\(run.trainer)", gpus: [plan.train?.gpus.first ?? 0], params: startParams
        )
        message = "Generating matched base and LoRA outputs. "
            + "The same prompts, seeds and settings apply to both."
    }

    func settleGeneration(_ agent: any PodAgent, services: [AgentService]) async throws {
        guard var generation, generation.volumeID == currentVolumeID else { return }
        if generation.state == .generating {
            let own = services.first { $0.name == "generate-\(generation.trainer)" && $0.runID == generation.runID }
            if own?.active == true { return }
            let files = try await agent.runFiles(runID: generation.runID)
            guard files.contains(where: { Self.isGeneratedOutput($0.path) }) else {
                generation.state = .failed
                generation.failure = "Generation ended without outputs. Read its saved log before retrying."
                self.generation = generation
                saveProjectRecord()
                persist()
                scheduleWatchdogSync()
                return
            }
            generation.state = .pending
            if own?.state != "exited" { generation.failure = "Generation was interrupted; available outputs are kept." }
            self.generation = generation
            saveProjectRecord()
            persist()
            scheduleWatchdogSync()
        }
        if generation.state == .pending { startAutomaticRetrieval() }
    }

    func retrieveGeneration() async throws {
        guard let source = generation?.sourceRunID, projectOwnsRun(source) else {
            throw StudioError.message("Open this comparison's original project before retrieving its outputs.")
        }
        guard var generation, generation.state == .pending, let agent, hasRunningPod,
              generation.volumeID == currentVolumeID else {
            throw StudioError.message("Connect this generation's storage to retrieve its outputs.")
        }
        let files = try await agent.runFiles(runID: generation.runID).filter {
            Self.isGeneratedOutput($0.path)
        }
        guard !files.isEmpty else { throw StudioError.message("No generated files are available yet.") }
        let folder = try resultsFolder(for: generation.runID)
        for file in files {
            try Task.checkCancellation()
            message = "Downloading generated output \(file.path)…"
            try await download(file, runID: generation.runID, into: folder, agent: agent)
        }
        generation.folder = folder.path
        let manifest = comparisonManifest(generation)
        let complete = manifest?.state == "complete" && manifest?.pairs.isEmpty == false
            && manifest?.pairs.allSatisfy { pair in
                comparisonFile(pair.basePath, in: generation) != nil
                    && comparisonFile(pair.loraPath, in: generation) != nil
            } == true
        generation.state = complete ? .saved : .failed
        generation.failure = complete ? nil
            : "Generation did not complete every base/LoRA pair. Available files are saved; inspect the run log."
        self.generation = generation
        saveProjectRecord()
        persist()
        scheduleWatchdogSync()
        message = complete ? "Generated outputs saved into this project. The cloud GPU can now be stopped."
            : generation.failure ?? "Generation did not finish."
    }

    nonisolated static func isGeneratedOutput(_ path: String) -> Bool {
        path == "comparison.json" || ["png", "jpg", "webp", "mp4"].contains((path as NSString).pathExtension)
    }

    func comparisonManifest(_ comparison: GeneratedComparison) -> ComparisonManifest? {
        guard let folder = comparison.folder,
              let expected = try? resultsFolder(for: comparison.runID),
              URL(fileURLWithPath: folder).resolvingSymlinksInPath().path == expected.path,
              let data = try? Data(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent("comparison.json"))
        else { return nil }
        return try? JSONDecoder().decode(ComparisonManifest.self, from: data)
    }

    func comparisonFile(_ path: String, in comparison: GeneratedComparison) -> URL? {
        guard let folder = comparison.folder, let expected = try? resultsFolder(for: comparison.runID),
              URL(fileURLWithPath: folder).resolvingSymlinksInPath().path == expected.path else { return nil }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.contains(where: { ["", ".", ".."].contains(String($0)) }) else { return nil }
        let root = URL(fileURLWithPath: folder).standardizedFileURL
        let file = root.appendingPathComponent(path).standardizedFileURL
        guard file.path.hasPrefix(root.path + "/"),
              file.resolvingSymlinksInPath().path.hasPrefix(root.path + "/"),
              FileManager.default.fileExists(atPath: file.path) else { return nil }
        return file
    }
}
