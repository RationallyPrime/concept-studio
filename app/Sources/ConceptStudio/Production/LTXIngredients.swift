import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

/// Frozen recipe metadata for a managed LTX-2.5 Ingredients clip rendered from an approved
/// Cast & World reference sheet. Preserves the exact sheet digest, ordered panel map, two-part
/// reviewed prompt, pinned 2.5 adapter and base model files, and required IC node inventory.
struct LTXIngredientsRecipe: Codable, Equatable, Sendable {
    // Set to the reviewed worker image digest only after L04/L05 screening establishes
    // a readable cast result against the no-sheet control.
    static let screenedWorkerImage: String? = nil
    static let needsL04Evidence =
        "Ingredients rendering stays gated until L04/L05 screening establishes a readable cast result "
            + "against the no-sheet control."

    static let adapterRepo = "Lightricks/LTX-2.5-22b-IC-LoRA-Ingredients"
    static let adapterRevision = "e7ab724d46630b9f8b974c7ed807826ab040f4e6"
    static let adapterFile = "ltx-2.5-22b-ic-lora-ingredients-0.9.safetensors"
    // L04 specifies the BF16 backbone; keep the exact BF16 pin rather than silently substituting
    // the app worker's current INT8 ConvRot weights, and record the unmeasured precision gap explicitly.
    static let baseTransformerFile = "ltx-2.5-22b-distilled-transformer-bf16.safetensors"
    static let encoderFile = "gemma4-12b-with-proj-ltx-2.5-bf16.safetensors"
    static let videoVAEFile = "ltx-2.5-video-vae-bf16.safetensors"
    static let audioVAEFile = "ltx-2.5-audio-vae-bf16.safetensors"
    static let workerTransformerFile = "ltx-2.5-22b-distilled-transformer-comfy-int8-convrot.safetensors"
    static let workerEncoderFile = "gemma4-12b-with-proj-ltx-2.5-comfy-int8-convrot.safetensors"
    static let precisionMismatchNote =
        "L04 specifies LTX-2.5 22B distilled BF16 and Gemma 4 projected BF16, whereas the current app worker "
            + "ships INT8 ConvRot weights. This precision difference is unmeasured; no INT8 substitution is performed."
    static let minimumReferenceFrames = 121

    let sheetID: UUID
    let sheetDigest: String
    let sheetWidth: Int
    let sheetHeight: Int
    let panels: [ShotReferenceSheet.ApprovedPanel]
    let sheetDescription: String
    let actionPrompt: String
    let referenceFrames: Int
    let adapterRepo: String
    let adapterRevision: String
    let adapterFile: String
    let baseTransformerFile: String
    let encoderFile: String
    let videoVAEFile: String
    let audioVAEFile: String
    let workerTransformerFile: String
    let workerEncoderFile: String
    let precisionMismatchNote: String

    static func requireScreenedEvidence() throws {
        guard screenedWorkerImage != nil else {
            throw StudioError.message(needsL04Evidence)
        }
    }
}

/// Native ComfyUI LTX-2.5 Ingredients workflow builder and strict preflight validator.
/// Freezes the director- or writer-supplied two-part prompt (`Reference sheet:` + `Generated video:`)
/// without synthesizing prose, binds the static reference video (repeated to >= 121 frames),
/// explicitly verifies the 2.5 Ingredients filename (rejecting 2.3 weights), and confirms reachable
/// IC reference encoding rather than a model-only LoRA load.
enum LTXIngredients {
    /// Structured two-part Ingredients prompt supplied by the director or LTX prompt writer.
    /// Never assembles prose from panel metadata.
    struct TwoPartPrompt: Codable, Equatable, Sendable {
        let sheetDescription: String
        let actionPrompt: String

        var combinedText: String {
            "Reference sheet: \(sheetDescription)\nGenerated video: \(actionPrompt)"
        }

        func validated() throws -> Self {
            let sheet = sheetDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            let action = actionPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !sheet.isEmpty else {
                throw StudioError.message(
                    "Provide a reviewed Reference sheet description before freezing an Ingredients take."
                )
            }
            guard !action.isEmpty else {
                throw StudioError.message(
                    "Provide a reviewed Generated video action prompt before freezing an Ingredients take."
                )
            }
            for (label, text) in [("Reference sheet", sheet), ("Generated video", action)] {
                let problems = ShotPromptCompiler.ltxProblems(in: text)
                guard problems.isEmpty else {
                    throw StudioError.message("\(label): " + problems.joined(separator: " "))
                }
            }
            return Self(sheetDescription: sheet, actionPrompt: action)
        }
    }

    /// Structured panel map passed to the prompt writer or inspection view (not prose).
    struct PanelFact: Equatable, Sendable {
        let order: Int
        let title: String
        let role: ShotReferenceSheet.PanelRole
        let position: String
        let areaFraction: Double
        let wearerName: String?
    }

    static func panelFacts(from approved: ShotReferenceSheet.Approved) -> [PanelFact] {
        approved.panels.sorted { $0.order < $1.order }.map { panel in
            PanelFact(
                order: panel.order,
                title: panel.title,
                role: panel.role,
                position: panel.position,
                areaFraction: panel.areaFraction,
                wearerName: panel.wearerName
            )
        }
    }

    /// Verifies the exact LTX-2.5 Ingredients weight filename and rejects 2.3 examples explicitly.
    static func validateAdapterFilename(_ filename: String) throws {
        let trimmed = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed == LTXIngredientsRecipe.adapterFile else {
            throw StudioError.message(
                "Ingredients requires the pinned LTX-2.5 adapter “\(LTXIngredientsRecipe.adapterFile)” "
                    + "(got “\(trimmed)”). Do not use 2.3 weights on the 2.5 backbone."
            )
        }
    }

    static func graph(
        id: UUID,
        sheetFilename: String,
        prompt: TwoPartPrompt,
        seed: Int,
        frames: Int,
        canvas: ShotCanvas,
        adapterFile: String = LTXIngredientsRecipe.adapterFile,
        strength: Double = 1.0
    ) throws -> JSONObject {
        try validateAdapterFilename(adapterFile)
        let cleanSheet = sheetFilename.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanSheet.isEmpty else {
            throw StudioError.message("Ingredients requires a frozen approved reference sheet image.")
        }
        guard strength.isFinite, strength > 0 else {
            throw StudioError.message("Ingredients adapter strength must be positive.")
        }
        guard ShotRenderModel.ltx25.isValid(frames), frames <= ShotRenderModel.ltx25.maxFrames else {
            throw StudioError.message("Choose a valid LTX-2.5 duration for Ingredients.")
        }
        guard frames >= LTXIngredientsRecipe.minimumReferenceFrames else {
            throw StudioError.message(
                "Ingredients requires at least \(LTXIngredientsRecipe.minimumReferenceFrames) frames "
                    + "(5 seconds at 24 fps) to honor the validated reference-video rule."
            )
        }
        guard canvas.width > 0, canvas.height > 0,
              canvas.width.isMultiple(of: 32), canvas.height.isMultiple(of: 32),
              canvas.width <= 6208, canvas.height <= 6208 else {
            throw StudioError.message(
                "Ingredients requires a valid LTX-2.5 canvas whose width and height are multiples of 32."
            )
        }
        let validatedPrompt = try prompt.validated()
        var draft = try H3CockpitGraph.Draft(LTXClip.template())
        // Pin L04's exact BF16 backbone explicitly rather than substituting the worker's INT8 ConvRot weights.
        draft.set("model", "unet_name", .string(LTXIngredientsRecipe.baseTransformerFile))
        draft.set("encoder", "clip_name", .string(LTXIngredientsRecipe.encoderFile))
        draft.set("videoVAE", "vae_name", .string(LTXIngredientsRecipe.videoVAEFile))
        draft.set("audioVAE", "vae_name", .string(LTXIngredientsRecipe.audioVAEFile))
        draft.set("video", "width", .int(canvas.width))
        draft.set("video", "height", .int(canvas.height))
        draft.set("video", "length", .int(frames))
        draft.set("audio", "frames_number", .int(frames))
        draft.set("prompt", "text", .string(validatedPrompt.combinedText))
        draft.set("noise", "noise_seed", .int(seed))
        draft.set("71", "filename_prefix", .string("ConceptStudio/" + id.uuidString))
        attachIngredientsNodes(
            to: &draft, sheetFilename: cleanSheet, frames: frames, adapterFile: adapterFile, strength: strength
        )
        let reachable = try draft.reachable(from: ["71"])
        try validateReachableGraph(reachable)
        return reachable
    }

    private static func attachIngredientsNodes(
        to draft: inout H3CockpitGraph.Draft,
        sheetFilename: String,
        frames: Int,
        adapterFile: String,
        strength: Double
    ) {
        draft.nodes["ic"] = .object([
            "class_type": .string("LTXICLoRALoaderModelOnly"),
            "inputs": .object([
                "model": .array([.string("model"), .int(0)]),
                "lora_name": .string(adapterFile),
                "strength_model": .double(strength),
            ]),
        ])
        draft.nodes["portrait"] = .object([
            "class_type": .string("LoadImage"),
            "inputs": .object(["image": .string(sheetFilename)]),
        ])
        draft.nodes["sheetRepeat"] = .object([
            "class_type": .string("RepeatImageBatch"),
            "inputs": .object([
                "image": .array([.string("portrait"), .int(0)]),
                "amount": .int(frames),
            ]),
        ])
        draft.nodes["baseReference"] = .object([
            "class_type": .string("LTXAddVideoICLoRAGuide"),
            "inputs": .object([
                "positive": .array([.string("conditioning"), .int(0)]),
                "negative": .array([.string("conditioning"), .int(1)]),
                "latent": .array([.string("video"), .int(0)]),
                "vae": .array([.string("videoVAE"), .int(0)]),
                "image": .array([.string("sheetRepeat"), .int(0)]),
                "frame_idx": .int(0),
                "strength": .double(strength),
                "latent_downscale_factor": .double(1.0),
                "crop": .string("disabled"),
                "use_tiled_encode": .bool(false),
                "tile_size": .int(256),
                "tile_overlap": .int(64),
                "use_streaming": .bool(false),
                "tile_frames": .int(97),
            ]),
        ])
        draft.nodes["baseCFG"] = .object([
            "class_type": .string("CFGGuider"),
            "inputs": .object([
                "model": .array([.string("ic"), .int(0)]),
                "positive": .array([.string("baseReference"), .int(0)]),
                "negative": .array([.string("baseReference"), .int(1)]),
                "cfg": .double(1.0),
            ]),
        ])
        draft.nodes["baseTrim"] = .object([
            "class_type": .string("LTXVCropGuides"),
            "inputs": .object([
                "positive": .array([.string("baseReference"), .int(0)]),
                "negative": .array([.string("baseReference"), .int(1)]),
                "latent": .array([.string("split"), .int(0)]),
            ]),
        ])
        draft.connect("av", "video_latent", from: "baseReference", output: 2)
        draft.connect("sample", "guider", from: "baseCFG")
        draft.connect("decodeVideo", "samples", from: "baseTrim", output: 2)
        draft.connect("decodeAudio", "samples", from: "split", output: 1)
    }

    /// Confirms the frozen graph actually routes the repeated reference video through IC guide encoding
    /// and cropping; a model-only LoRA load without reachable IC conditioning is refused.
    static func validateReachableGraph(_ nodes: JSONObject) throws {
        let draft = H3CockpitGraph.Draft(nodes)
        guard nodes["ic"]?.objectValue?["class_type"] == .string("LTXICLoRALoaderModelOnly"),
              let loraName = draft.input("ic", "lora_name")?.stringValue else {
            throw StudioError.message(
                "Ingredients requires LTXICLoRALoaderModelOnly; a model-only LoRA load cannot count as Ingredients."
            )
        }
        try validateAdapterFilename(loraName)
        guard draft.input("model", "unet_name") == .string(LTXIngredientsRecipe.baseTransformerFile),
              draft.input("encoder", "clip_name") == .string(LTXIngredientsRecipe.encoderFile) else {
            throw StudioError.message(
                "Ingredients requires L04's pinned BF16 backbone (\(LTXIngredientsRecipe.baseTransformerFile) and "
                    + "\(LTXIngredientsRecipe.encoderFile)); do not silently substitute INT8 ConvRot weights."
            )
        }
        guard nodes["portrait"]?.objectValue?["class_type"] == .string("LoadImage"),
              nodes["sheetRepeat"]?.objectValue?["class_type"] == .string("RepeatImageBatch"),
              let repeatCount = draft.input("sheetRepeat", "amount")?.intValue,
              repeatCount >= LTXIngredientsRecipe.minimumReferenceFrames,
              draft.input("sheetRepeat", "image") == .array([.string("portrait"), .int(0)]) else {
            throw StudioError.message(
                "Ingredients requires a reachable RepeatImageBatch of at least "
                    + "\(LTXIngredientsRecipe.minimumReferenceFrames) frames from the approved sheet."
            )
        }
        guard nodes["baseReference"]?.objectValue?["class_type"] == .string("LTXAddVideoICLoRAGuide"),
              draft.input("baseReference", "image") == .array([.string("sheetRepeat"), .int(0)]),
              draft.input("baseReference", "frame_idx") == .int(0),
              nodes["baseTrim"]?.objectValue?["class_type"] == .string("LTXVCropGuides"),
              draft.input("av", "video_latent") == .array([.string("baseReference"), .int(2)]),
              draft.input("decodeVideo", "samples") == .array([.string("baseTrim"), .int(2)]),
              draft.input("baseCFG", "model") == .array([.string("ic"), .int(0)]) else {
            throw StudioError.message(
                "Ingredients graph must route the static reference video through LTXAddVideoICLoRAGuide "
                    + "and LTXVCropGuides into sampling and video decode."
            )
        }
    }
}

extension ProductionProject {
    /// Freezes a managed LTX-2.5 Ingredients take from the shot's approved Cast & World reference sheet.
    /// Refuses missing sheets, stale approvals, mismatched canvas, invalid 2.3 weights, or sub-121-frame
    /// shots before retaining or uploading any media. Keeps the baseline LTX clip path untouched.
    func freezeLTXIngredientsTake(
        scene: PrevisScene,
        shot: Shot,
        plan: ShotPlan,
        prompt: LTXIngredients.TwoPartPrompt,
        seed: Int,
        adapterFile: String = LTXIngredientsRecipe.adapterFile,
        strength: Double = 1.0
    ) throws -> TakeRecord {
        guard shot.model == .ltx25 else {
            throw StudioError.message("Ingredients rendering requires an LTX-2.5 shot.")
        }
        guard let sheet = try referenceSheet(sceneID: scene.id, shotID: shot.id),
              let approved = sheet.approved else {
            throw StudioError.message(
                "Approve a Cast & World reference sheet for this shot before rendering with Ingredients."
            )
        }
        let issues = validateApprovedReferenceSheet(approved, scene: scene, shot: shot, plan: plan)
        guard issues.isEmpty else {
            throw StudioError.message(
                "The approved reference sheet is out of date: " + issues.map(\.message).joined(separator: " ")
            )
        }
        let canvas = try ShotFrame(shot: shot, plan: plan).resolution()
        guard approved.pixelWidth == canvas.width, approved.pixelHeight == canvas.height else {
            throw StudioError.message(
                "The approved reference sheet (\(approved.pixelWidth)×\(approved.pixelHeight)) does not match "
                    + "the shot canvas (\(canvas.width)×\(canvas.height)). Approve a fresh sheet for this canvas."
            )
        }
        guard let sheetURL = ReferenceAssetPaths.confinedURL(
                  relativePath: approved.imagePath, in: directory, requireExisting: true
              ),
              try RunArtifacts.sha256(of: sheetURL) == approved.imageDigest else {
            throw StudioError.message(
                "The approved reference sheet image is missing or changed on disk. Approve a fresh sheet."
            )
        }
        let validatedPrompt = try prompt.validated()
        try LTXIngredients.validateAdapterFilename(adapterFile)

        let retained = try retainTakeInput(
            sheetURL,
            role: "reference_sheet",
            slot: "Approved Cast & World reference sheet",
            sourceID: approved.id.uuidString,
            socket: .init(node: "portrait", input: "image")
        )
        guard retained.digest == approved.imageDigest else {
            throw StudioError.message("The approved reference sheet changed while freezing this take.")
        }
        return try buildIngredientsTake(.init(
            scene: scene, shot: shot, plan: plan, approved: approved, canvas: canvas,
            retained: retained, prompt: validatedPrompt, seed: seed, adapterFile: adapterFile, strength: strength
        ))
    }

    private struct IngredientsFreezeContext {
        let scene: PrevisScene
        let shot: Shot
        let plan: ShotPlan
        let approved: ShotReferenceSheet.Approved
        let canvas: ShotCanvas
        let retained: TakeInput
        let prompt: LTXIngredients.TwoPartPrompt
        let seed: Int
        let adapterFile: String
        let strength: Double
    }

    private func buildIngredientsTake(_ ctx: IngredientsFreezeContext) throws -> TakeRecord {
        let takeID = UUID()
        let graph = try LTXIngredients.graph(
            id: takeID,
            sheetFilename: (ctx.retained.retainedPath as NSString).lastPathComponent,
            prompt: ctx.prompt,
            seed: ctx.seed,
            frames: ctx.shot.frameCount,
            canvas: ctx.canvas,
            adapterFile: ctx.adapterFile,
            strength: ctx.strength
        )
        let recipe = LTXIngredientsRecipe(
            sheetID: ctx.approved.id,
            sheetDigest: ctx.approved.imageDigest,
            sheetWidth: ctx.approved.pixelWidth,
            sheetHeight: ctx.approved.pixelHeight,
            panels: ctx.approved.panels.sorted { $0.order < $1.order },
            sheetDescription: ctx.prompt.sheetDescription,
            actionPrompt: ctx.prompt.actionPrompt,
            referenceFrames: ctx.shot.frameCount,
            adapterRepo: LTXIngredientsRecipe.adapterRepo,
            adapterRevision: LTXIngredientsRecipe.adapterRevision,
            adapterFile: ctx.adapterFile,
            baseTransformerFile: LTXIngredientsRecipe.baseTransformerFile,
            encoderFile: LTXIngredientsRecipe.encoderFile,
            videoVAEFile: LTXIngredientsRecipe.videoVAEFile,
            audioVAEFile: LTXIngredientsRecipe.audioVAEFile,
            workerTransformerFile: LTXIngredientsRecipe.workerTransformerFile,
            workerEncoderFile: LTXIngredientsRecipe.workerEncoderFile,
            precisionMismatchNote: LTXIngredientsRecipe.precisionMismatchNote
        )
        let request = TakeRequest(
            recipeID: .clip,
            seed: ctx.seed,
            expectedFrameCount: ctx.shot.frameCount,
            graph: graph,
            renderModel: .ltx25,
            branches: [],
            routes: ctx.plan.routes,
            beats: [.init(text: ctx.prompt.combinedText, frameCount: ctx.shot.frameCount)],
            reviewedPrompt: ctx.prompt.combinedText,
            requestedSeconds: ctx.plan.duration(for: ctx.shot),
            automaticVRAMProfile: false
        )
        var take = TakeRecord(
            takeID: takeID, shotID: ctx.shot.id, sceneRevision: ctx.scene.revision,
            request: request, inputs: [ctx.retained]
        )
        take.ingredients = recipe
        return take
    }
}
