import SwiftUI

/// Training-screen pieces of GPUJourneyView, kept apart for SwiftLint's type and file length caps.
extension GPUJourneyView {
    /// The open project's own training destination; another project's repository never shows here.
    @ViewBuilder var trainingDestinationFields: some View {
        TextField(
            "Save trained model to",
            text: Binding(get: { session.trainingOutputRepo }, set: { session.trainingOutputRepo = $0 }),
            prompt: Text("your-name/model-name")
        )
        Toggle("Keep the trained model private", isOn: Binding(
            get: { session.trainingOutputPrivate }, set: { session.trainingOutputPrivate = $0 }
        ))
        .disabled(session.project?.job.adultContent == true)
    }
}

extension GPUJourneyView {
    /// What is still to do before training, with a way to the step for the first of it. Before renting or
    /// restarting a computer it says why to finish first: the computer bills while it waits.
    @ViewBuilder func prerequisitesNotice(beforeBilling: Bool) -> some View {
        let missing = session.trainingPrerequisites
        if let first = missing.first {
            StudioNotice(
                "Before training, "
                    + ModelTable.sentenceList(missing.map(\.missing), conjunction: "and") + "."
                    + (beforeBilling ? " A running cloud GPU bills while it waits, so do this first "
                        + "unless you need it to caption." : ""),
                symbol: "exclamationmark.circle"
            )
            Button("Go to \(first.step.title)") { session.step = first.step }
        }
    }
}

extension GPUJourneyView {
    var trainingDatasetRepo: String {
        workspace.publishedRepeatRun?.datasetRepo ?? datasetRepo
    }

    var canStartTraining: Bool {
        session.canPrepareTraining && !workspace.isBusy && !workspace.isTraining
            &&
            (workspace
                .needsTrainingImageSwap || (workspace.hasRunningPod && workspace.trainingUnavailableReason == nil))
            && workspace.fittingTrainingIssue == nil && (workspace.usesLocalDataset || !trainingDatasetRepo.isEmpty)
    }

    func startTraining() async {
        guard canStartTraining else { return }
        await session.fillDefaultTrainingOutput()
        if workspace.usesRegularization { await session.prepareChatGPTModels() }
        guard canStartTraining, workspace === session.gpu else { return }
        await workspace.train(
            datasetRepo: datasetRepo, output: session.trainingOutput,
            captureLocal: session.captureTrainingInputs,
            regularizationCaptioning: session.regularizationCaptioning
        )
    }

    /// Where the repeated run's inputs come from, told from the dataset training will actually use.
    var repeatNotice: String {
        if workspace.fittingDigest != nil {
            return "The saved Ref2VA settings and paired photographs are selected for a new run."
        }
        if workspace.usesLocalDataset {
            return "Saved settings are loaded. Training captures the current included media and saved captions."
        }
        guard let published = workspace.publishedRepeatRun else {
            return "Saved settings are loaded. That run uploaded its inputs directly, so training uses this "
                + "project's published dataset."
        }
        return published.datasetRevision == nil
            ? "Saved settings are loaded. This run did not record a dataset revision; the latest revision of "
            + "its dataset, \(published.datasetRepo), will be used."
            : "The next run repeats a saved dataset revision. Settings above remain editable."
    }

    var trainingDatasetRevision: String? {
        if let published = workspace.publishedRepeatRun { return published.datasetRevision }
        return workspace.datasetRevision.isEmpty ? nil : workspace.datasetRevision
    }
}
