import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

/// Frozen recipe metadata for a managed LTX-2.5 Ingredients clip rendered from an approved
/// Cast & World reference sheet. Preserves the exact sheet digest, ordered panel map, two-part
/// reviewed prompt, pinned 2.5 adapter and base model files, and required IC node inventory.
struct LTXIngredientsRecipe: Codable, Equatable, Sendable {
    static let adapterRepo = "Lightricks/LTX-2.5-22b-IC-LoRA-Ingredients"
    static let adapterRevision = "e7ab724d46630b9f8b974c7ed807826ab040f4e6"
    static let adapterFile = "ltx-2.5-22b-ic-lora-ingredients-0.9.safetensors"
    /// The director picks one. L04 specifies BF16. INT8 is what ordinary LTX clips use.
    enum Backbone: String, Codable, CaseIterable, Sendable {
        case bf16, int8

        var title: String {
            self == .bf16 ? "BF16" : "INT8"
        }

        var transformerFile: String {
            self == .bf16 ? "ltx-2.5-22b-distilled-transformer-bf16.safetensors"
                : "ltx-2.5-22b-distilled-transformer-comfy-int8-convrot.safetensors"
        }

        var encoderFile: String {
            self == .bf16 ? "gemma4-12b-with-proj-ltx-2.5-bf16.safetensors"
                : "gemma4-12b-with-proj-ltx-2.5-comfy-int8-convrot.safetensors"
        }

        var note: String {
            self == .bf16 ? "The files the Ingredients test recipe asks for. A pod needs about 68 GB extra for them."
                : "The files ordinary LTX clips use. Ingredients has not been compared on them. Treat it as a trial."
        }
    }

    static let videoVAEFile = "ltx-2.5-video-vae-bf16.safetensors"
    static let audioVAEFile = "ltx-2.5-audio-vae-bf16.safetensors"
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
    let backbone: Backbone
    let baseTransformerFile: String
    let encoderFile: String
    let videoVAEFile: String
    let audioVAEFile: String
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

    /// The director's own words, kept with the shot and tied to the exact sheet they describe.
    struct Wording: Codable, Equatable, Sendable {
        var sheetDigest: String
        var description: String
        /// Nil follows the shot's own text.
        var action: String?
        /// Nil is BF16.
        var backbone: LTXIngredientsRecipe.Backbone?
    }

    /// Everything Ingredients needs that this server does not list. Empty means ready.
    static func missing(in info: JSONObject, for backbone: LTXIngredientsRecipe.Backbone) -> [String] {
        let nodes = [
            "LTXICLoRALoaderModelOnly", "LTXAddVideoICLoRAGuide", "RepeatImageBatch", "LTXVCropGuides", "CFGGuider",
        ].filter { info[$0]?.objectValue == nil }
        let files: [(kind: String, input: String, file: String)] = [
            ("UNETLoader", "unet_name", backbone.transformerFile),
            ("CLIPLoader", "clip_name", backbone.encoderFile),
            ("VAELoader", "vae_name", LTXIngredientsRecipe.videoVAEFile),
            ("VAELoader", "vae_name", LTXIngredientsRecipe.audioVAEFile),
            ("LTXICLoRALoaderModelOnly", "lora_name", LTXIngredientsRecipe.adapterFile),
        ]
        return nodes + files.filter { item in
            let input = info[item.kind]?.objectValue?["input"]?.objectValue
            let field = (input?["required"]?.objectValue?[item.input] ?? input?["optional"]?.objectValue?[item.input])?
                .arrayValue
            let choices = field?.first?.arrayValue ?? field?.dropFirst().first?.objectValue?["options"]?.arrayValue
            return choices?.contains(.string(item.file)) != true
        }.map(\.file)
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
        backbone: LTXIngredientsRecipe.Backbone = .bf16,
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
        draft.set("model", "unet_name", .string(backbone.transformerFile))
        draft.set("encoder", "clip_name", .string(backbone.encoderFile))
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
        try validateReachableGraph(reachable, backbone: backbone)
        return reachable
    }

    private static func attachIngredientsNodes(
        to draft: inout H3CockpitGraph.Draft,
        sheetFilename: String,
        frames: Int,
        adapterFile: String,
        strength: Double
    ) {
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
        LTXClip.attachICLoRAGuide(
            to: &draft,
            adapterFile: adapterFile,
            strength: strength,
            imageSourceNode: "sheetRepeat",
            latentDownscaleFactor: 1.0
        )
        draft.connect("decodeAudio", "samples", from: "split", output: 1)
    }

    /// Confirms the frozen graph actually routes the repeated reference video through IC guide encoding
    /// and cropping; a model-only LoRA load without reachable IC conditioning is refused.
    static func validateReachableGraph(_ nodes: JSONObject, backbone: LTXIngredientsRecipe.Backbone) throws {
        let draft = H3CockpitGraph.Draft(nodes)
        guard nodes["ic"]?.objectValue?["class_type"] == .string("LTXICLoRALoaderModelOnly"),
              let loraName = draft.input("ic", "lora_name")?.stringValue else {
            throw StudioError.message(
                "Ingredients requires LTXICLoRALoaderModelOnly; a model-only LoRA load cannot count as Ingredients."
            )
        }
        try validateAdapterFilename(loraName)
        guard draft.input("model", "unet_name") == .string(backbone.transformerFile),
              draft.input("encoder", "clip_name") == .string(backbone.encoderFile) else {
            throw StudioError.message(
                "This Ingredients take was approved with the \(backbone.title) files "
                    + "\(backbone.transformerFile) and \(backbone.encoderFile). Its workflow names others."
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
    /// The approved sheet, if this shot can render from it as it stands. Reads the project without changing it.
    func ingredientsSheet(scene: PrevisScene, shot: Shot, plan: ShotPlan) throws -> ShotReferenceSheet.Approved {
        guard shot.model == .ltx25 else {
            throw StudioError.message("Ingredients rendering requires an LTX-2.5 shot.")
        }
        guard plan.source(for: .first) == .none, plan.source(for: .last) == .none else {
            throw StudioError.message(
                "Ingredients rendering cannot be combined with first or last keyframes in the current graph."
            )
        }
        guard plan.ltxDraftOnly != true else {
            throw StudioError.message(
                "Ingredients rendering cannot be combined with single-stage LTX draft mode."
            )
        }
        guard plan.timedGuide == nil else {
            throw StudioError.message("Ingredients rendering does not support timed guides.")
        }
        guard shot.frameCount >= LTXIngredientsRecipe.minimumReferenceFrames else {
            throw StudioError.message("Ingredients needs a shot of at least 5 seconds.")
        }
        guard plan.routes.allSatisfy({ $0.method == .textOnly }) else {
            throw StudioError.message(
                "Remove identity adapter or RefPack routes before freezing an Ingredients take; "
                    + "cast consistency comes from the approved reference sheet."
            )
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
        return approved
    }

    /// Freezes a managed LTX-2.5 Ingredients take from the shot's approved Cast & World reference sheet.
    /// Refuses missing sheets, stale approvals, mismatched canvas, invalid 2.3 weights, or sub-121-frame
    /// shots before retaining or uploading any media. Keeps the baseline LTX clip path untouched.
    func freezeLTXIngredientsTake(
        scene: PrevisScene,
        shot: Shot,
        plan: ShotPlan,
        prompt: LTXIngredients.TwoPartPrompt,
        seed: Int,
        backbone: LTXIngredientsRecipe.Backbone = .bf16,
        adapterFile: String = LTXIngredientsRecipe.adapterFile,
        strength: Double = 1.0
    ) throws -> TakeRecord {
        try requireWritableScene(scene.id)
        guard scene.shots.contains(shot), seed >= 0 else {
            throw StudioError.message("Choose a planned shot in this scene and a nonnegative seed.")
        }
        let approved = try ingredientsSheet(scene: scene, shot: shot, plan: plan)
        let canvas = try ShotFrame(shot: shot, plan: plan).resolution()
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
            retained: retained, prompt: validatedPrompt, seed: seed, backbone: backbone,
            adapterFile: adapterFile, strength: strength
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
        let backbone: LTXIngredientsRecipe.Backbone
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
            backbone: ctx.backbone,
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
            backbone: ctx.backbone,
            baseTransformerFile: ctx.backbone.transformerFile,
            encoderFile: ctx.backbone.encoderFile,
            videoVAEFile: LTXIngredientsRecipe.videoVAEFile,
            audioVAEFile: LTXIngredientsRecipe.audioVAEFile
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
        take.setup = ctx.scene.pinnedBlocking(for: ctx.shot.id)
            .map { .init(shot: ctx.shot, blocking: $0, plan: ctx.plan) }
        take.execution.modelRevisions = [LTXIngredientsRecipe.adapterRepo: LTXIngredientsRecipe.adapterRevision]
        take.runName = ctx.plan.runName
        take.runNumber = try ctx.plan.runNumber(after: takes(sceneID: ctx.scene.id, shotID: ctx.shot.id))
        return take
    }
}

extension ShotPlan {
    /// The reviewed wording for this exact sheet. A description written for another sheet is refused.
    func ingredientsPrompt(
        for shot: Shot, sheet: ShotReferenceSheet.Approved
    ) throws -> LTXIngredients.TwoPartPrompt {
        guard let ingredients else {
            throw StudioError.message("Describe what each panel of the sheet shows.")
        }
        guard ingredients.sheetDigest == sheet.imageDigest else {
            throw StudioError.message("The sheet has changed since you described it. Check the description.")
        }
        return try LTXIngredients.TwoPartPrompt(
            sheetDescription: ingredients.description, actionPrompt: ingredients.action ?? shotText(for: shot)
        ).validated()
    }
}
