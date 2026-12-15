import SwiftUI

struct AdvancedTrainingControls: View {
    @Bindable var workspace: GPUWorkspace

    var body: some View {
        let row = workspace.effectiveModelRow
        Form {
            if row.resolution.multiple {
                LabeledContent("Image resolution buckets") {
                    HStack {
                        ForEach(workspace.resolutionChoices, id: \.self) { resolution in
                            Toggle("\(resolution) px", isOn: Binding(
                                get: { workspace.trainingResolutions.contains(resolution) },
                                set: { workspace.selectResolution(resolution, selected: $0) }
                            ))
                        }
                    }
                }.help("Choose one or more image sizes. Video dimensions come from approved clips.")
            } else {
                Picker("Training resolution", selection: $workspace.resolution) {
                    ForEach(workspace.resolutionChoices, id: \.self) { Text("\($0) px").tag($0) }
                }
                .help("Sets photo training and generated-output resolution. Video dimensions come from approved clips.")
            }
            if row.recipe.checkpoints.editable { checkpointControls }
            if workspace.nativeRecipeHook != nil { guidanceControls }
            if row.recipe.checkpoints.editable {
                Text(
                    "Checkpoint precision changes saved weights; it does not change the model's training precision. "
                        + "Choose at least one image bucket and positive step and checkpoint values."
                )
                .font(.callout).foregroundStyle(StudioStyle.supportingText)
            }
            TextField("LoRA rank", value: $workspace.rank, format: .number.grouping(.never))
                .help("How much detail the small trained add-on can hold. Higher values use more memory.")
            TextField("LoRA alpha", value: $workspace.alpha, format: .number.grouping(.never))
            TextField("Batch size", value: $workspace.batchSize, format: .number.grouping(.never))
                .disabled(workspace.fittingDigest != nil)
            TextField("Gradient accumulation", value: $workspace.accumulation, format: .number.grouping(.never))
            TextField("Learning rate", value: $workspace.learningRate, format: .number)
                .help("How much the model changes at each step. Keep the default for your first run.")
            if workspace.editsTrainerSettings { trainerSettingControls }
            if workspace.fittingDigest == nil {
                regularizationControls
                TrainingAugmentationControls(workspace: workspace)
            }
            TextField("Triggers", text: $workspace.triggerWords).disabled(workspace.fittingDigest != nil)
            TextField("Caption profile", text: $workspace.profile)
            TextField("Training seed", value: $workspace.seed, format: .number)
            if workspace.trainingDatasetContainsVideo, row.video != nil {
                Text(
                    "Video training uses every frame at the dimensions and rate approved in Images. To change a "
                        + "clip's dimensions or length, approve its segment again, then caption and publish it. "
                        + "The trainer refuses hidden cropping or truncation."
                )
                .font(.callout).foregroundStyle(StudioStyle.supportingText)
            }
            Toggle("Keep a caption model on GPU 0 while training", isOn: $workspace.keepCaptionServer)
            if workspace.keepCaptionServer {
                LabeledContent("Caption model", value: workspace.captionModel)
                    .textSelection(.enabled)
                Text("Choose this model on Captioning, with the provider My cloud GPU / custom server.")
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
            }
            StudioTermsHelp(terms: Self.definitionTerms)
        }.formStyle(.columns)
    }

    private static let definitionTerms: [StudioTerm] = [
        .trainingSteps,
        .checkpoint,
        .precision,
        .safetensors,
        .bucketing,
        .resolution,
        .trainingAdapter,
        .guidancePreservation,
        .rank,
        .alpha,
        .learningRate,
        .batchSize,
        .gradientAccumulation,
        .captionDropout,
        .gradientCheckpointing,
        .optimizer,
        .learningRateSchedule,
        .warmup,
        .regularization,
        .regularizationImages,
        .seed,
        .trigger,
        .captionFormat,
        .vllm,
        .capQwen,
    ]

    @ViewBuilder private var trainerSettingControls: some View {
        TextField("Caption dropout", value: $workspace.trainerSettings.captionDropout, format: .number)
            .help(
                "The share of training images seen without their caption, from 0 to 1. A little dropout "
                    + "helps the result respond to short prompts; 0 always trains with the caption."
            )
        Toggle("Gradient checkpointing", isOn: $workspace.trainerSettings.gradientCheckpointing)
            .help(
                "Recomputes intermediate results instead of keeping them: slower, but uses far less GPU memory. "
                    + "Larger batches and 1024 px usually need it on."
            )
        Picker("Optimizer", selection: $workspace.trainerSettings.optimizer) {
            ForEach(TrainerSettings.optimizers, id: \.0) { Text($0.1).tag($0.0) }
            if !TrainerSettings.optimizers.contains(where: { $0.0 == workspace.trainerSettings.optimizer }) {
                Text("Saved: " + workspace.trainerSettings.optimizer).tag(workspace.trainerSettings.optimizer)
            }
        }
        .help("How each step's change is computed. The 8-bit variant keeps its state in less GPU memory.")
        Picker("Learning-rate schedule", selection: $workspace.trainerSettings.lrScheduler) {
            ForEach(TrainerSettings.schedulers, id: \.0) { Text($0.1).tag($0.0) }
        }
        .help(
            "How the learning rate changes over the run: held constant, raised over the first steps and then "
                + "held, or lowered smoothly to zero by the last step."
        )
        if workspace.trainerSettings.usesWarmup {
            TextField("Warmup steps", value: $workspace.trainerSettings.lrWarmupSteps, format: .number.grouping(.never))
                .help("Steps at the start over which the learning rate rises to its full value.")
        }
    }

    @ViewBuilder private var regularizationControls: some View {
        if let offer = workspace.regularizationOffer {
            Toggle("Use my own regularisation images", isOn: Binding(
                get: { workspace.ownRegularizationImages },
                set: { selected in
                    workspace.ownRegularizationImages = selected
                    if selected { workspace.regularizationOn = true }
                }
            )).disabled(offer.mode == .folder)
            if workspace.ownRegularizationImages {
                LabeledContent("Class-image folder") {
                    HStack {
                        Text(
                            workspace.regularizationFolder?.lastPathComponent
                                ??
                                (workspace
                                    .regularizationRemotePath == nil ? "Choose a folder" : "Saved on this cloud GPU")
                        )
                        Button("Choose…") {
                            if let folder = ProjectAccess.chooseFolder(prompt: "Use regularisation images") {
                                workspace.regularizationFolder = folder
                                workspace.regularizationRemotePath = nil
                                workspace.regularizationOn = true
                            }
                        }
                    }
                }
                Text(
                    "The project's captioner describes these images before upload, without your concept triggers. "
                        + "Your original files and captions stay in their folder."
                )
                .font(.callout).foregroundStyle(StudioStyle.supportingText)
            }
            if workspace.usesRegularization {
                TextField("Regularisation strength", value: $workspace.regularizationWeight, format: .number)
                    .help(
                        "How much each class image counts compared with one of yours. "
                            + "\(String(format: "%g", offer.weight)) is the default for this model."
                    )
            }
            Text(offer.note).font(.callout).foregroundStyle(StudioStyle.supportingText)
        } else {
            LabeledContent("Regularisation") {
                Text(
                    workspace.exactModelRow?.regularization?.note
                        ?? "Choose a listed model to see its regularisation support."
                )
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private var checkpointControls: some View {
        TextField(
            "Save checkpoint every (steps)",
            value: $workspace.checkpointEvery,
            format: .number.grouping(.never)
        )
        TextField(
            "Keep last checkpoints",
            value: $workspace.checkpointRetention,
            format: .number.grouping(.never)
        )
        .help("Zero keeps all checkpoints. More checkpoints use more storage.")
        Picker("Saved checkpoint precision", selection: $workspace.checkpointPrecision) {
            Text("Float32 · full precision").tag("float32")
            Text("Float16 · smaller files").tag("float16")
            Text("BFloat16").tag("bfloat16")
            if ["fp16", "fp32", "bf16"].contains(workspace.checkpointPrecision) {
                Text("Imported: " + workspace.checkpointPrecision).tag(workspace.checkpointPrecision)
            }
        }
    }

    @ViewBuilder private var guidanceControls: some View {
        Picker("Training adapter", selection: $workspace.h3TrainingAdapter) {
            Text(automaticAdapterLabel).tag(H3TrainingAdapter.automatic)
            ForEach(H3TrainingAdapter.policy.files.map(\.name), id: \.self) { name in
                Text(H3TrainingAdapter.label(name)).tag(H3TrainingAdapter.named(name))
            }
            if workspace.h3SavedRecipeHasNoAdapter || workspace.h3TrainingAdapter == .off {
                Text(workspace.fittingDigest == nil ? "None · imported recipe" : "None · Ref2VA")
                    .tag(H3TrainingAdapter.off)
            }
        }
        .disabled(workspace.fittingDigest != nil)
        .help(
            "A frozen add-on that absorbs the model's undistillation while your LoRA trains, and is left out "
                + "when you generate. Circlestone's suits photographs; Ostris's keeps the model's video knowledge."
        )
        if workspace.h3GuidanceLossAllowed {
            Toggle("Guidance preservation loss", isOn: $workspace.guidanceLoss)
                .help("Adds guidance-preservation training work to protect the model's distilled behaviour.")
            TextField("Guidance loss target", text: $workspace.guidanceTargetText)
                .help("A number from 0 to 20, such as 3.5. Imported two-value ranges are also preserved.")
        } else {
            LabeledContent("Guidance preservation loss", value: "Off required · Circlestone adapter")
            Text(
                "The Circlestone adapter requires ordinary training with guidance preservation loss off. "
                    + "Choose the Ostris adapter to edit guidance settings."
            )
            .font(.callout).foregroundStyle(StudioStyle.supportingText)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var automaticAdapterLabel: String {
        let policy = H3TrainingAdapter.policy
        return "Automatic · \(H3TrainingAdapter.label(policy.imageDefault)) for photos, "
            + "\(H3TrainingAdapter.label(policy.videoDefault)) with clips"
    }
}
