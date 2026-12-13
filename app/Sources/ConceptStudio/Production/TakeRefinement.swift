import ConceptCore
import Foundation

extension TakeRecord {
    var isRefinement: Bool {
        origin == "refine"
    }

    var displayRecipe: String {
        isRefinement ? "H3 latent refinement" : request.recipeID.title
    }

    var refinementSourceDigest: String? {
        guard isRefinement else { return nil }
        return inputs.first { $0.role == "latent" }?.sourceID
    }
}

extension ProductionProject {
    /// A new take, using the chosen movie's own engine, weights and saved diffusion state.
    /// No edits to the current choice, placements or parent receipt.
    func freezeRefinement(sceneID: String, shotID: String, takeID: UUID) throws -> TakeRecord {
        try requireChosenTake(takeID, shotID: shotID, sceneID: sceneID)
        let parent = try take(sceneID: sceneID, shotID: shotID, id: takeID)
        let latents = parent.outputs.filter { $0.role == .latent }
        guard parent.request.renderModel != .ltx25, parent.request.stage == .generateOnly,
              !parent.isServerlessPost, parent.execution.attemptID == takeID,
              let movie = parent.completedMovie, movie.format == "mp4",
              let media = movie.media, media.covers(request: parent.request),
              latents.count == 1, let latent = latents.first, latent.format == "h3latent" else {
            throw StudioError.message("Choose a completed H3 take with its original movie and saved latent.")
        }
        let variant = try parent.serverlessVariant
        guard parent.execution.modelRevisions?[H3VideoVariant.repo] == variant.revision,
              parent.requiredHubDigests.allSatisfy({ parent.execution.hubFiles?[$0]?.sha256 == $0 }) else {
            throw StudioError.message("Restore the original serverless model and reference pins before refining.")
        }
        for output in [movie, latent] {
            let url = try reviewMovieURL(output, sceneID: sceneID, shotID: shotID, takeID: takeID)
            guard url.pathExtension == output.format, output.byteCount > 0,
                  try url.resourceValues(forKeys: [.fileSizeKey]).fileSize == output.byteCount,
                  try RunArtifacts.sha256(of: url) == output.digest else {
                throw StudioError.message("Restore the original movie and latent before refining this take.")
            }
        }
        var inputs = parent.inputs.filter { $0.socket != nil && ($0.role == "adapter" || $0.role == "refpack") }
        inputs.append(TakeInput(
            role: "latent", slot: "Original H3 latent and guides", sourceID: movie.digest,
            socket: .init(node: "15", input: "run_name"), digest: latent.digest, retainedPath: latent.relativePath
        ))
        var child = try TakeRecord(
            takeID: UUID(), shotID: shotID, sceneRevision: parent.sceneRevision,
            request: parent.request.refinement(latent: latent), inputs: inputs
        )
        child.origin = "refine"
        child.refinementSourceCanvas = .init(width: media.width, height: media.height)
        child.parentTakeID = parent.id
        child.execution.hubFiles = parent.execution.hubFiles
        child.execution.modelRevisions = parent.execution.modelRevisions
        return child
    }
}

private extension TakeRequest {
    func refinement(latent: TakeOutput) throws -> Self {
        let template = try H3CockpitGraph.bundled()
        var result = self
        result.stage = .enhanceOnly
        result.refPackWindows = nil // The recorded token counts were for the original canvas.
        result.branches.formIntersection([.flexAttention, .sageAttention, .sparseAttention, .feta, .nag, .int8Backend])
        result.submittedPath = nil
        result.submittedDigest = nil
        let settings: H3CockpitGraph.Overrides = [
            .init(node: "15", input: "run_name"): .string(latent.digest + ".h3latent"),
            .init(node: "15", input: "run_number"): .int(0),
            .init(node: "15", input: "next_free"): .bool(false),
            .init(node: "81", input: "if_exists"): .string("error"),
            .init(node: "140", input: "pixel_upscale"): .string("off"),
            .init(node: "140", input: "interpolation"): .string("off"),
            .init(node: "140", input: "hdr"): .string("off"),
        ]
        var draft = try H3CockpitGraph.Draft(template.prompt(
            for: template.defaults, stage: result.stage, branches: result.branches, overrides: settings
        ))
        let source = H3CockpitGraph.Draft(graph)
        for name in ["seed", "seed_from_run", "crf"] {
            guard let value = source.input("15", name) else {
                throw StudioError.message("Restore the original H3 seed and video quality settings.")
            }
            draft.set("15", name, value)
        }
        // The parent has already resolved dynamic presets, its memory profile, Hub names and strengths.
        // Keep those nodes exactly, but let the app wire the fresh Run and Enhance endpoints.
        for id in draft.nodes.keys where id != "15" && id != "81" && id != "140" {
            guard let node = graph[id],
                  node.objectValue?["class_type"] == draft.nodes[id]?.objectValue?["class_type"] else {
                throw StudioError.message("Restore the original H3 engine settings to refine this take.")
            }
            draft.nodes[id] = node
        }
        guard let denoise = draft.value(ShotPlan.refineDenoise)?.doubleValue, denoise > 0, denoise <= 1 else {
            throw StudioError.message("Choose an H3 take with refinement denoise above zero and at most one.")
        }
        // Guide PNGs travel in the retained archive, never as live LoadImage connections.
        draft.set("192", "start_frame", nil)
        draft.set("192", "end_frame", nil)
        draft.removeInputs(on: "192", prefix: "picture_")
        result.graph = try draft.reachable(from: [result.stage.outputNodeID])
        return result
    }
}
