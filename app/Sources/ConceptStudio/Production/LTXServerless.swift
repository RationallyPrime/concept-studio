import ConceptCore
import CryptoKit
import Foundation
import PrevisCore

extension ShotPlan {
    var supportsLTXQueue: Bool {
        routes.allSatisfy { $0.method == .textOnly || $0.method == .adapter }
    }
}

extension TakeRecord {
    /// The queue cache contains the backbone. The two IC adapters have separate access grants and pins.
    var ltxICAdapter: HubArtifactOrigin? {
        if ingredients != nil {
            return HubArtifactOrigin(
                kind: .model, repo: LTXIngredientsRecipe.adapterRepo, commit: LTXIngredientsRecipe.adapterRevision,
                path: LTXIngredientsRecipe.adapterFile,
                sha256: "ff873a5beada3c579a8137c7c53343916f78bcc9a529ba910143073fe8715e95"
            )
        }
        if pixelPromotion != nil {
            return HubArtifactOrigin(
                kind: .model, repo: LTXPixelPromotion.adapterRepo, commit: LTXPixelPromotion.adapterRevision,
                path: LTXPixelPromotion.adapterFile,
                sha256: "984851b769ea2bcb4c9e0a239a7676239e42c6a6001ddc69943b41ff0b283c1d"
            )
        }
        return nil
    }

    var ltxModelRevisions: [String: String] {
        let route = ServerlessRenderRoute.ltx25
        var result = [route.repo: route.revision]
        if let ic = ltxICAdapter { result[ic.repo] = ic.commit }
        return result
    }

    var isLTXTransfer: Bool {
        request.renderModel == .ltx25 && !isServerlessPost
    }

    var ltxLocalInputs: [TakeInput] {
        inputs.filter { input in
            input.socket != nil && (input.role != "adapter" || (input.hubSources == nil && input.publishedRepo == nil))
        }
    }

    /// Rebuild from the frozen facts before staging private files or incurring a charge.
    func checkLTXRecipe(in directory: URL) throws {
        guard isLTXTransfer, request.recipeID == .clip, !hasTimedGuide,
              execution.retainLatent != true, request.batchCount == 1, request.seed >= 0,
              request.fps == FrameGrid.fps, ShotPlan(routes: request.routes).supportsLTXQueue,
              !request.reviewedPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let canvas = ShotFrame.resolution(for: request) else {
            throw StudioError.message(ServerlessRenderRoute.unsupportedLTX)
        }
        guard execution.modelRevisions == ltxModelRevisions else {
            throw StudioError.message("The LTX model revision changed. Prepare this shot again.")
        }
        let expected: JSONObject
        if let ic = ltxICAdapter {
            guard request.branches.isEmpty, request.routes.allSatisfy({ $0.method == .textOnly }),
                  request.ltxSingleStageDraft != true, inputs.count == 1, let input = inputs.first else {
                throw StudioError.message(ServerlessRenderRoute.unsupportedLTX)
            }
            let file = (input.retainedPath as NSString).lastPathComponent
            if let sheet = ingredients, pixelPromotion == nil {
                let prompt = LTXIngredients.TwoPartPrompt(
                    sheetDescription: sheet.sheetDescription, actionPrompt: sheet.actionPrompt
                )
                guard input.role == "reference_sheet", input.sourceID == sheet.sheetID.uuidString,
                      input.digest == sheet.sheetDigest, input.socket == .init(node: "portrait", input: "image"),
                      sheet.sheetWidth == canvas.width, sheet.sheetHeight == canvas.height,
                      sheet.referenceFrames == request.expectedFrameCount,
                      prompt.combinedText == request.reviewedPrompt,
                      sheet.adapterRepo == ic.repo, sheet.adapterRevision == ic.commit, sheet.adapterFile == ic.path,
                      sheet.baseTransformerFile == sheet.backbone.transformerFile,
                      sheet.encoderFile == sheet.backbone.encoderFile,
                      sheet.videoVAEFile == LTXIngredientsRecipe.videoVAEFile,
                      sheet.audioVAEFile == LTXIngredientsRecipe.audioVAEFile,
                      let strength = request.controls["ic.strength_model"]?.doubleValue, strength <= 1 else {
                    throw StudioError.message("Review the approved sheet and Ingredients model files again.")
                }
                expected = try LTXIngredients.graph(
                    id: id, sheetFilename: file, prompt: prompt, seed: request.seed, frames: request.expectedFrameCount,
                    canvas: canvas, backbone: sheet.backbone, strength: strength
                )
            } else if let pixel = pixelPromotion, ingredients == nil {
                guard origin == "pixel_upscale", parentTakeID == pixel.sourceTakeID, input.role == "source",
                      input.sourceID == pixel.sourceTakeID.uuidString, input.digest == pixel.sourceDigest,
                      input.socket == .init(node: "source", input: "file"), pixel.targetCanvas == canvas,
                      pixel.frameCount == request.expectedFrameCount, pixel.fps == request.fps,
                      pixel.audioTracks == (pixel.reusesOriginalAudio ? 1 : 0),
                      pixel.referenceDownscaleFactor == LTXPixelPromotion.referenceDownscaleFactor,
                      pixel.adapterRepo == ic.repo, pixel.adapterRevision == ic.commit,
                      pixel.adapterFile == ic.path else {
                    throw StudioError.message("Review the chosen draft and Pixel 2× model files again.")
                }
                expected = try LTXPixelUpscale.graph(
                    id: id, sourceFilename: file, prompt: request.reviewedPrompt, seed: request.seed,
                    frames: request.expectedFrameCount,
                    sourceSize: .init(width: pixel.sourceWidth, height: pixel.sourceHeight),
                    reusesOriginalAudio: pixel.reusesOriginalAudio
                )
            } else {
                throw StudioError.message(ServerlessRenderRoute.unsupportedLTX)
            }
        } else {
            try checkClipInputs(in: directory)
            expected = try LTXClip.graph(
                id: id, prompt: request.reviewedPrompt, seed: request.seed, frames: request.expectedFrameCount,
                canvas: canvas, inputs: inputs, draft: request.ltxSingleStageDraft == true
            )
        }
        guard request.graph == expected else {
            throw StudioError.message("The frozen LTX recipe changed. Prepare this shot again.")
        }
    }

    private func checkClipInputs(in directory: URL) throws {
        let endpoints = ShotFrameEndpoint.allCases.filter { request.branches.contains($0.branch) }
        let keys = inputs.filter { $0.socket != nil && $0.role != "adapter" }
        let adapters = inputs.filter { $0.role == "adapter" }
        let routes = request.routes.filter { $0.method == .adapter }
        guard adapters.count == routes.count, endpoints.count == keys.count, request.branches.count == keys.count,
              inputs.allSatisfy({ $0.socket != nil || $0.role == "plate" }) else {
            throw StudioError.message(ServerlessRenderRoute.unsupportedLTX)
        }
        for (index, adapter) in adapters.enumerated() {
            try adapter.checkLTXIdentity(routes[index], index: index, in: directory)
        }
        for (endpoint, key) in zip(endpoints, keys) {
            let node = endpoint == .first ? "88" : "90"
            guard key.slot == endpoint.branch.rawValue, key.role == key.slot,
                  key.socket == .init(node: node, input: "image") else {
                throw StudioError.message("The LTX frame order changed. Check the keys in Staging.")
            }
        }
    }

    func ltxPayload(in directory: URL, pins: [String: RenderHubFile] = [:]) throws -> JSONObject {
        try checkLTXRecipe(in: directory)
        var graph = H3CockpitGraph.Draft(request.graph)
        var assets = JSONObject()
        for input in inputs {
            guard let socket = input.socket else { continue }
            if input.role == "adapter" {
                graph.set(socket, .string("conceptstudio/" + input.digest + ".safetensors"))
                continue
            }
            let ext = (input.retainedPath as NSString).pathExtension.lowercased()
            guard input.role == "source" ? ["mp4", "mov"].contains(ext) : ext == "png" else {
                throw StudioError.message("Check the format of \(input.slot).")
            }
            graph.set(socket, .string(input.digest + "." + ext))
            if let pin = pins[input.digest] {
                guard pin.sha256 == input.digest, pin.bytes > 0 else {
                    throw StudioError.message("Check the private upload for \(input.slot).")
                }
                assets[socket.node] = pin.value
            } else {
                let data = try input.ltxData(in: directory)
                guard data.count <= RunPodServerless.maxRequestBytes * 3 / 4 else {
                    throw StudioError.message("Review the private transfer for \(input.slot).")
                }
                assets[socket.node] = .object([
                    "sha256": .string(input.digest), "data": .string(data.base64EncodedString()),
                ])
            }
        }
        return ["graph": .object(graph.nodes), "assets": .object(assets)]
    }

    /// Keep identity order and strength in the graph, even when two roles share one checkpoint.
    mutating func pinLTXIdentity(
        _ payload: JSONObject, hub: RenderHub, pins: [String: RenderHubFile] = [:]
    ) async throws -> JSONObject {
        let adapters = inputs.filter { $0.role == "adapter" }
        var origins = adapters.flatMap { $0.hubSources ?? [] }
        if let ic = ltxICAdapter { origins.append(ic) }
        let remote = Set(origins.map(\.sha256) + adapters.filter { $0.publishedRepo != nil }.map(\.digest))
        let resolved = try await hub.resolve(
            remote,
            repositories: adapters.compactMap(\.publishedRepo),
            origins: origins
        )
        let files = pins.merging(resolved) { _, remote in remote }
        let ordered = try adapters.map { input -> JSONValue in
            guard let pin = files[input.digest], pin.sha256 == input.digest, pin.bytes > 0,
                  pin.url.lowercased().hasSuffix(".safetensors") else {
                throw StudioError.message("Check the selected LTX checkpoint for \(input.slot).")
            }
            return pin.value
        }
        guard let graph = payload["graph"]?.objectValue else {
            throw StudioError.message(ServerlessRenderRoute.unsupportedLTX)
        }
        for index in inputs.indices {
            guard let socket = inputs[index].socket else { continue }
            inputs[index].stagedName = H3CockpitGraph.value(at: socket, in: graph)?.stringValue
            if inputs[index].role == "adapter" { inputs[index].checkpointVerified = true }
        }
        if !files.isEmpty { execution.hubFiles = files }
        var result = payload
        if let ic = ltxICAdapter {
            guard let file = files[ic.sha256] else { throw StudioError.message("Check access to \(ic.repo).") }
            result["ic_adapter"] = file.value
        }
        if ordered.count == 1 { result["adapter"] = ordered[0] }
        if ordered.count > 1 { result["adapters"] = .array(ordered) }
        return result
    }
}

extension TakeInput {
    fileprivate func checkLTXIdentity(_ route: ShotRoute, index: Int, in directory: URL) throws {
        guard socket == .init(node: "adapter\(index)", input: "lora_name"), slot == route.slug,
              strength == route.strength, (0 ... 100).contains(route.strength),
              let file = ReferenceAssetPaths.confinedURL(relativePath: retainedPath, in: directory),
              file.pathExtension.lowercased() == "safetensors", try RunArtifacts.sha256(of: file) == digest,
              try HubImportedAdapter.inspectAdapter(
                  file, metadata: [], sourceRepo: hubSources?.first?.repo, sourcePath: hubSources?.first?.path
              ).model == .ltx25 else {
            throw StudioError.message("Restore the selected LTX-2.5 identity checkpoint.")
        }
        if let id = route.importedAdapterID {
            guard id.uuidString == sourceID, checkpointVerified == true,
                  let sources = hubSources, sources.count == 1, let source = sources.first,
                  source.kind == .model, source.sha256 == digest, source.commit.wholeMatch(of: /[a-f0-9]{40}/) != nil,
                  source.path.lowercased().hasSuffix(".safetensors") else {
                throw StudioError
                    .message("Restore the selected LTX-2.5 identity checkpoint from its pinned Hub revision.")
            }
        } else {
            guard hubSources == nil, let run = route.runID, let checkpoint = route.checkpoint,
                  let sourceID, sourceID.hasSuffix("/\(run)/\(checkpoint)"),
                  file.lastPathComponent == (checkpoint as NSString).lastPathComponent else {
                throw StudioError.message("Review the saved training run and checkpoint for \(slot).")
            }
        }
    }

    func ltxData(in directory: URL) throws -> Data {
        guard let url = ReferenceAssetPaths.confinedURL(relativePath: retainedPath, in: directory) else {
            throw StudioError.message("Restore \(slot) before rendering.")
        }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard !data.isEmpty, SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest,
              role == "source" || data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else {
            throw StudioError.message("The prepared LTX input changed. Review \(slot) again.")
        }
        return data
    }
}

extension TakeRecord {
    /// The choice or approval can change while the transfer or the endpoint is being prepared.
    func verifyLTXSource(in project: ProductionProject, sceneID: String) throws {
        if let pixel = pixelPromotion {
            try project.requireChosenTake(pixel.sourceTakeID, shotID: shotID, sceneID: sceneID)
            let parent = try project.take(sceneID: sceneID, shotID: shotID, id: pixel.sourceTakeID)
            guard parent.isPromotableLTXDraft, let movie = parent.completedMovie,
                  movie.digest == pixel.sourceDigest, let media = movie.media,
                  media.width == pixel.sourceWidth, media.height == pixel.sourceHeight,
                  media.frameCount == pixel.frameCount, media.audioTracks == pixel.audioTracks,
                  request.seed == parent.request.seed,
                  request.reviewedPrompt == parent.pixelPromotionPrompt else {
                throw StudioError.message("The chosen draft changed. Review Pixel 2× again.")
            }
        }
        if let sheet = ingredients {
            guard let current = try project.referenceSheet(sceneID: sceneID, shotID: shotID)?.approved,
                  current.id == sheet.sheetID, current.imageDigest == sheet.sheetDigest,
                  current.panels.sorted(by: { $0.order < $1.order }) == sheet.panels,
                  let scene = project.scenes.first(where: { $0.id == sceneID }),
                  let shot = scene.shots.first(where: { $0.id == shotID }),
                  project.validateApprovedReferenceSheet(
                      current, scene: scene, shot: shot, plan: ShotPlan(routes: request.routes)
                  ).isEmpty else {
                throw StudioError.message("The approved reference sheet changed. Review Ingredients again.")
            }
        }
    }
}
