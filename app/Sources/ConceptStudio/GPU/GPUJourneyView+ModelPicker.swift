import SwiftUI

extension GPUJourneyView {
    /// The picker and, for a model whose licence notice is on, the notice, a link to the licence and the size of the
    /// first download. All are direct children of the surrounding form, so a model without a notice lays out as a
    /// bare picker.
    @ViewBuilder var trainerPicker: some View {
        let options = workspace.trainingModelOptions(advancedUser: session.advancedUser)
        let chosen = workspace.needsTrainingModel ? nil
            : options.first { $0.tag == workspace.baseModel }?.tag
        if !workspace.demoMode {
            AdapterUsePicker(session: session)
            Text(workspace.adapterUse?.promise()
                ?? "Studio picks the training model from your answer. You can also choose one yourself below.")
                .font(.callout).foregroundStyle(StudioStyle.supportingText)
                .fixedSize(horizontal: false, vertical: true)
        }
        Picker("Training model", selection: Binding<String?>(
            get: { chosen }, set: { if let model = $0 { workspace.pickTrainingModel(model) } }
        )) {
            if chosen == nil {
                // A model chosen with Advanced on stays named after Advanced is off again.
                Text(workspace.needsTrainingModel ? "Choose a model"
                    : workspace.exactModelRow?.displayName ?? workspace.baseModel).tag(String?.none)
            }
            ForEach(options, id: \.tag) { option in
                Text(option.label).tag(Optional(option.tag))
            }
        }
        .disabled(workspace.isBusy || workspace.isTraining)
        if !workspace.needsTrainingModel { modelFacts }
    }

    /// What is known about the chosen model: its trainers, how far the recipe was checked, the GPU, and its licence.
    @ViewBuilder private var modelFacts: some View {
        let pairings = workspace.modelTable.pairings(modelRef: workspace.baseModel)
        if pairings.count > 1 {
            Picker("Trainer", selection: Binding(
                get: { workspace.trainer },
                set: { workspace.chooseTrainingTrainer($0) }
            )) {
                ForEach(pairings, id: \.trainer) { row in
                    Text(trainerTitle(row.trainer) + (row.recipeStatus == .unverified ? " · Unverified recipe" : ""))
                        .tag(row.trainer)
                }
            }
            .disabled(workspace.isBusy || workspace.isTraining)
        }
        if let row = workspace.exactModelRow {
            if row.recipeStatus == .unverified {
                StudioNotice(
                    "Unverified recipe. Nobody has measured these settings in Studio yet. " +
                        (row.trainingNotice ?? ""),
                    symbol: "exclamationmark.triangle"
                )
            } else if let known = row.trainingNotice {
                fact(known)
            }
            if !workspace.demoMode { fact(workspace.gpuRequirement(for: row)) }
        }
        if let mismatch = session.captionFormatMismatch { StudioNotice(mismatch, symbol: "text.bubble") }
        if let row = workspace.selectedLicenceRow, row.firstUseLicence != nil || row.license.showNotice {
            ModelLicenceNotice(licence: row.license)
            if row.license.showNotice {
                Text(row.recipeStatus == .unverified
                    ? "Repository files total about \(String(format: "%.1f", row.source.firstDownloadGB)) GB. "
                    + row.source.downloadNote
                    : "The first run downloads about \(String(format: "%.1f", row.source.firstDownloadGB)) GB "
                    + "of model files to the cloud GPU.")
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        if let note = workspace.exactModelRow?.usageNote {
            Text(note).font(.callout).foregroundStyle(StudioStyle.supportingText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func fact(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(StudioStyle.supportingText)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func trainerTitle(_ trainer: String) -> String {
        switch trainer {
        case "aitoolkit": "AI Toolkit"
        case "musubi": "musubi-tuner"
        case "ltx": "LTX trainer"
        default: trainer
        }
    }
}
