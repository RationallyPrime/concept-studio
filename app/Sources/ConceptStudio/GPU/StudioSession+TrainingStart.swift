import Foundation

/// What Start training checks and does, for its button and for an AI app's training job.
@MainActor extension StudioSession {
    var trainingDatasetRepo: String {
        gpu.publishedRepeatRun?.datasetRepo ?? repoID
    }

    var canStartTraining: Bool {
        canPrepareTraining && !gpu.isBusy && !gpu.isTraining && !gpu.needsTrainingModel
            && (gpu.needsTrainingImageSwap || (gpu.hasRunningPod && gpu.trainingUnavailableReason == nil))
            && gpu.fittingTrainingIssue == nil && (gpu.usesLocalDataset || !trainingDatasetRepo.isEmpty)
    }

    func startTraining() async {
        guard canStartTraining else { return }
        let workspace = gpu
        await fillDefaultTrainingOutput()
        if workspace.usesRegularization { await prepareChatGPTModels() }
        guard canStartTraining, workspace === gpu else { return }
        await workspace.train(
            datasetRepo: repoID, output: trainingOutput, captureLocal: captureTrainingInputs,
            regularizationCaptioning: regularizationCaptioning
        )
    }
}
