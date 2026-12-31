import ConceptCore
import SwiftUI

// The first question about an adapter: a film or still pictures. The answers and the models behind them are the
// model table's `uses`. Nothing is chosen until someone answers it or picks a model.

@MainActor
extension GPUWorkspace {
    /// Renting for training, and starting it, wait for this.
    var needsTrainingModel: Bool {
        !demoMode && !trainingModelChosen && fittingDigest == nil
    }

    /// A choice someone made, kept with the project. A model the rented GPU can't train stays unchosen.
    func pickTrainingModel(_ model: String) {
        chooseTrainingModel(model)
        guard baseModel == model else { return }
        trainingModelChosen = true
        saveProjectRecord()
    }

    func recordTrainingChoices(in record: inout ProjectTrainingRecord) {
        record.trainAudio = trainAudio
        record.usesPublishedDataset = trainsFromPublishedDataset
        // Another project's run can hold the GPU, so this project's saved choice may not be in use yet. Keep it.
        if trainingModelChosen { record.trainingModel = baseModel }
    }

    func restoreTrainingChoices(_ record: ProjectTrainingRecord) {
        trainAudio = record.trainAudio
        trainsFromPublishedDataset = record.usesPublishedDataset
        trainingModelChosen = false
        guard let model = record.trainingModel, modelTable.row(modelRef: model) != nil else { return }
        chooseTrainingModel(model)
        trainingModelChosen = baseModel == model
    }

    var adapterUse: ModelTable.Use? {
        trainingModelChosen ? modelTable.use(ofModel: baseModel) : nil
    }

    /// The GPU a model needs, with today's price for the cheapest one that fits.
    func gpuRequirement(for row: ModelRow) -> String {
        let needs = "It needs a GPU with at least \(row.gpu.minVRAMGB) GB of memory."
        let fits = offers.filter { $0.memory >= row.gpu.minVRAMGB && $0.cloud == .secure && $0.stock() != .none }
        guard let cheapest = fits.min(by: { $0.price < $1.price }) else {
            return needs + (hasProvider ? " Refresh prices to see what one costs now."
                : " Connect RunPod to see what one costs now.")
        }
        return needs + " \(cheapest.name) costs about \(StudioMoney.perHour(cheapest.price)) now."
    }
}

extension ModelTable.Use {
    /// What the adapter is good for, with what Studio itself can't do with it yet.
    func promise(loadsAdapters: Bool = ServerlessRenderRoute.stillWorkerLoadsAdapters) -> String {
        [detail, AdapterModel(rawValue: model)?.limit(loadsAdapters: loadsAdapters)]
            .compactMap(\.self).joined(separator: " ")
    }
}

@MainActor
extension StudioSession {
    /// Answers the question. A project without captions also takes the caption format that model reads, so the
    /// first captions are already the right ones.
    func chooseAdapterUse(_ use: ModelTable.Use) {
        guard let row = gpu.modelTable.row(id: use.model) else { return }
        gpu.pickTrainingModel(row.modelRef)
        guard gpu.baseModel == row.modelRef, !demoMode, let project,
              project.allMedia.allSatisfy(\.caption.isBlank) else { return }
        let format = gpu.datasetContainsVideo ? row.captions.videoProfile ?? row.captions.imageProfile
            : row.captions.imageProfile
        guard format != project.job.profile, (try? selectedSkill().profiles())?.contains(format) == true else { return }
        self.project?.job.profile = format
        saveProject()
    }

    /// Captions already written for another model. Training still works, but this is worth knowing first.
    var captionFormatMismatch: String? {
        guard let row = gpu.exactModelRow, gpu.adapterUse != nil, let project,
              !project.allMedia.allSatisfy(\.caption.isBlank),
              ![row.captions.imageProfile, row.captions.videoProfile].contains(project.job.profile) else { return nil }
        let titles = gpu.modelTable.captionTitles
        return "Your captions use the format \(titles[project.job.profile] ?? project.job.profile). "
            + "\(row.shortName) reads \(titles[row.captions.imageProfile] ?? row.captions.imageProfile). "
            + "Choose that format in Captioning and write the captions again for the best result."
    }
}

struct AdapterUsePicker: View {
    let session: StudioSession
    var title = "What is this adapter for?"
    var workspace: GPUWorkspace {
        session.gpu
    }

    var body: some View {
        Picker(title, selection: Binding<String?>(
            get: { workspace.adapterUse?.id },
            set: { id in
                if let use = workspace.modelTable.uses.first(where: { $0.id == id }) { session.chooseAdapterUse(use) }
            }
        )) {
            if workspace.adapterUse == nil {
                Text(workspace.trainingModelChosen ? "Something else" : "Choose…").tag(String?.none)
            }
            ForEach(workspace.modelTable.uses) { Text($0.title).tag(Optional($0.id)) }
        }
        .disabled(workspace.isBusy || workspace.isTraining)
    }
}
