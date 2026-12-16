import ConceptCore
import Foundation

enum WarmCheckpointComparisonLimits {
    static let maxPrompts = 2
    static let maxSeeds = 2
}

enum WarmCheckpointComparisonStatus: Equatable {
    case ready(runID: String, checkpointPath: String, defaultPrompt: String, defaultSeed: Int)
    case unavailable(String)
}

extension TrainingRun {
    /// Explains why a run cannot run matched base-vs-LoRA comparison generation yet, reading
    /// solely from the model table so model-specific rules stay table-driven.
    func generationUnsupportedReason(in table: ModelTable = .shared) -> String? {
        guard !supportsGeneration(in: table) else { return nil }
        if let row = modelRow(in: table) {
            if row.architecture.modelExtra["assistant_lora_path"] != nil {
                return "Comparison generation is not yet connected for \(row.displayName). "
                    + "It trains with a frozen training adapter that must be verified out of inference "
                    + "on a GPU separately before enabling base-vs-LoRA comparisons. "
                    + "Generation supports \(table.generationModelList) checkpoints."
            }
            return "Generation supports \(table.generationModelList) checkpoints. This run uses \(row.displayName)."
        }
        return "Generation supports \(table.generationModelList) checkpoints. This run uses \(baseModel)."
    }
}

extension GPUWorkspace {
    /// Whether the chosen sample-sheet row can run a small base-vs-LoRA comparison right now on
    /// this warm training GPU without starting a second rental or uploading to Hugging Face.
    func warmCheckpointComparisonStatus(for row: SampleGrid.Row) -> WarmCheckpointComparisonStatus {
        guard !demoMode else {
            return .unavailable("The demo has no trained weights. Comparison uses a real checkpoint.")
        }
        guard let grid = sampleGrid, let origin = sampleGridSource, currentSampleSource == origin,
              grid.runID == origin.runID, grid.rows.contains(row) else {
            return .unavailable("These sample pictures are not from the run on screen. Refresh them before comparing.")
        }
        guard !row.base, let checkpoint = row.checkpoint else {
            return .unavailable(row.base
                ? "These pictures are the untrained base model. Pick a saved checkpoint row to compare."
                : "\(row.title) has no saved checkpoint left to compare.")
        }
        guard let run = monitoredRun, run.runID == origin.runID, projectFolder != nil,
              projectOwnsRun(run.runID) else {
            return .unavailable("Open this run's project and stay on its warm training GPU before comparing.")
        }
        if let reason = run.generationUnsupportedReason(in: modelTable) {
            return .unavailable(reason)
        }
        if let reason = generationUnavailableReason(run.trainer) {
            return .unavailable(reason)
        }
        if isTraining {
            return .unavailable(
                "Wait for training to finish before comparing this checkpoint against the base on this GPU."
            )
        }
        if resultNeedsSaving {
            return .unavailable("Retrieve the pending outputs before comparing this checkpoint on this GPU.")
        }
        if generation?.state == .generating {
            return .unavailable("Finish the active comparison before starting another.")
        }
        return .ready(
            runID: run.runID, checkpointPath: checkpoint,
            defaultPrompt: grid.prompts.first ?? triggerWords, defaultSeed: grid.seed ?? 42
        )
    }

    func warmComparisons(for row: SampleGrid.Row) -> [GeneratedComparison] {
        guard let origin = sampleGridSource, currentSampleSource == origin,
              let checkpoint = row.checkpoint else { return [] }
        return generations.filter { $0.sourceRunID == origin.runID && $0.checkpoint == checkpoint }.reversed()
    }

    func activeWarmComparison(for row: SampleGrid.Row) -> GeneratedComparison? {
        guard let current = generation, current.state != .saved,
              let origin = sampleGridSource, currentSampleSource == origin,
              let checkpoint = row.checkpoint,
              current.sourceRunID == origin.runID, current.checkpoint == checkpoint else { return nil }
        return current
    }

    func generateWarmCheckpointComparison(
        row: SampleGrid.Row, prompts: [String], seeds: [Int],
        inferenceSteps: Int? = nil, videoFrames: Int? = nil
    ) async {
        await perform {
            try await self.startWarmCheckpointComparison(
                row: row, prompts: prompts, seeds: seeds,
                inferenceSteps: inferenceSteps, videoFrames: videoFrames
            )
        }
    }

    /// Runs a small matched base-vs-LoRA comparison for `row` directly on its warm training pod
    /// (or from a Mac copy saved in this project) without a second rental or Hugging Face fallback.
    func startWarmCheckpointComparison(
        row: SampleGrid.Row, prompts: [String], seeds: [Int],
        inferenceSteps: Int? = nil, videoFrames: Int? = nil
    ) async throws {
        let readyRunID: String
        let checkpointPath: String
        switch warmCheckpointComparisonStatus(for: row) {
        case let .unavailable(reason):
            throw StudioError.message(reason)
        case let .ready(runID, path, _, _):
            readyRunID = runID
            checkpointPath = path
        }
        guard let run = runHistory.first(where: { $0.runID == readyRunID }) else {
            throw StudioError.message("This run is no longer recorded in the open project.")
        }
        guard !prompts.isEmpty, prompts.count <= WarmCheckpointComparisonLimits.maxPrompts,
              !seeds.isEmpty, seeds.count <= WarmCheckpointComparisonLimits.maxSeeds else {
            throw StudioError.message(
                "Keep this warm-GPU comparison small: enter 1–\(WarmCheckpointComparisonLimits.maxPrompts) prompts "
                    + "and 1–\(WarmCheckpointComparisonLimits.maxSeeds) seeds."
            )
        }
        let checkpoint = RunFile(path: checkpointPath, size: 0, sha256: "")
        try await startComparison(
            run: run, checkpoint: checkpoint, prompts: prompts, seeds: seeds,
            inferenceSteps: inferenceSteps, videoFrames: videoFrames,
            allowPublishedFallback: false
        )
    }
}
