import ConceptCore
import Foundation

/// Frozen before the user accepts a specific transfer. Only the larger inputs need private storage.
struct ServerlessPost: Equatable {
    struct Media: Equatable {
        let input: TakeInput
        let file: RefPackPublishing.File
        var onHub: Bool
    }

    let takeID: UUID
    let inputs: [TakeInput]
    let retainedPins: [String: RenderHubFile]
    let media: [Media]
    let destination: RepoID?
    let ltxGraph: JSONObject?

    static func inlineBudget(reserved: Int) -> Int {
        RunPodServerless.maxRequestBytes - reserved - 16 * 1024
    }

    private static func extensions(for input: TakeInput, take: TakeRecord) -> [String] {
        switch input.role {
        case "source", "placement": ["mp4", "mov"]
        case "dialogue": ["wav"]
        case "mask": ["png"]
        case "reference_sheet", "startFrame", "endFrame": take.isLTXTransfer ? ["png"] : []
        case "adapter" where take.isLTXTransfer: ["safetensors"]
        case "latent" where take.isRefinement: ["h3latent"]
        default: []
        }
    }

    init(take: TakeRecord, project: ProductionProject, owner: @MainActor () async throws -> String?) async throws {
        guard take.isServerlessPost || take.isLTXTransfer,
              !take.inputs.isEmpty else {
            throw StudioError.message("Choose one repair or finishing pass for this request.")
        }
        try take.checkRefinementWorker()
        inputs = take.inputs
        retainedPins = take.isRefinement ? take.execution.hubFiles ?? [:] : [:]
        ltxGraph = take.isLTXTransfer ? take.request.graph : nil
        if take.isLTXTransfer { try take.checkLTXRecipe(in: project.directory) }
        var local = take.isLTXTransfer ? take.ltxLocalInputs : inputs
        var reserved = JSONValue.object(take.request.graph).pythonDumpsData().count
        if take.isRefinement {
            local = inputs.filter { $0.role != "refpack" && $0.role != "adapter" }
            guard local.count == 1, local.first?.role == "latent", take.refinementSourceDigest != nil,
                  Set(retainedPins.keys) == take.requiredHubDigests else {
                throw StudioError.message("Restore the original take’s saved latent and pinned Hub files.")
            }
            // A bundle layout can be larger than the remaining inline budget.
            var copy = take
            let request = try copy.stageHubInputs(files: retainedPins) { ($0.digest + ".h3latent", .null) }
            reserved = JSONValue.object(request).pythonDumpsData().count
        }
        var rows = try local.map { input -> Media in
            guard let socket = input.socket, H3CockpitGraph.value(at: socket, in: take.request.graph) != nil,
                  let url = ReferenceAssetPaths.confinedURL(relativePath: input.retainedPath, in: project.directory),
                  let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0,
                  try RunArtifacts.sha256(of: url) == input.digest else {
                throw StudioError.message("Restore \(input.slot) before sending it to the worker.")
            }
            let ext = url.pathExtension.lowercased()
            let allowed = Self.extensions(for: input, take: take)
            guard allowed.contains(ext) else { throw StudioError.message("Check the format of \(input.slot).") }
            let file = RefPackPublishing.File(
                url: url, path: input.digest + "." + ext, sha256: input.digest, bytes: size
            )
            return Media(input: input, file: file, onHub: input.role == "adapter")
        }
        // Charge base64 against the whole envelope, leaving room for the pinned URLs, digests and queue policy.
        var remaining = Self.inlineBudget(reserved: reserved)
        guard remaining > 0 else { throw StudioError.message("Reduce the request size to fit the render queue.") }
        for index in rows.indices.sorted(by: { rows[$0].file.bytes < rows[$1].file.bytes }) {
            if rows[index].onHub { continue }
            let encoded = (rows[index].file.bytes + 2) / 3 * 4
            if encoded > remaining { rows[index].onHub = true } else { remaining -= encoded }
        }
        if rows.contains(where: \.onHub) {
            guard let owner = try await owner(), !owner.isEmpty else {
                throw StudioError
                    .message("Sign in to Hugging Face in Settings to stage large inputs in a private dataset.")
            }
            destination = try RepoID("\(owner)/conceptstudio-takes")
        } else {
            destination = nil
        }
        takeID = take.id
        media = rows
    }

    /// Whether the worker reads any of this from the person's Hugging Face account.
    var readsHub: Bool {
        destination != nil || !retainedPins.isEmpty
    }

    @MainActor func pin(hub: RenderHub, client: () throws -> HubClient) async throws -> [String: RenderHubFile] {
        if !retainedPins.isEmpty {
            let origins = try retainedPins.values.map { file -> HubArtifactOrigin in
                let source = try HubArtifactLocation(file.url)
                guard let path = source.file, source.revision.wholeMatch(of: /[0-9a-f]{40}/) != nil else {
                    throw StudioError.message("Restore the frozen Hub links on the original take.")
                }
                return HubArtifactOrigin(
                    kind: source.kind, repo: source.repo.id, commit: source.revision, path: path, sha256: file.sha256
                )
            }
            let resolved = try await hub.resolve(Set(retainedPins.keys), repositories: [], origins: origins)
            guard retainedPins == resolved else {
                throw StudioError.message("The original adapter or RefPack no longer matches its pinned files.")
            }
        }
        guard let destination else { return retainedPins }
        let files = media.filter(\.onHub).map(\.file)
        let origins = try await RefPackPublishing.publishFiles(
            files, repo: destination, client: client(), message: "Stage frozen movie inputs from Concept Studio"
        )
        do {
            let pins = try await hub.resolve(Set(files.map(\.sha256)), repositories: [], origins: origins)
            guard files.allSatisfy({ pins[$0.sha256]?.bytes == $0.bytes }) else {
                throw StudioError.message("A pinned movie has the wrong size.")
            }
            return pins.merging(retainedPins) { _, parent in parent }
        } catch {
            throw StudioError.message(
                "The media is in \(destination.id). Check the worker’s read access to that private dataset. "
                    + "Nothing was rented. " + error.localizedDescription
            )
        }
    }
}

extension TakeRecord {
    var isServerlessPost: Bool {
        repair != nil || finish != nil || isRefinement
    }

    var serverlessVariant: ServerlessRenderRoute {
        get throws {
            if request.renderModel == .ltx25 {
                if finish != nil { return .fl2va }
                guard !isServerlessPost, execution.retainLatent != true else {
                    throw StudioError.message(ServerlessRenderRoute.unsupportedLTX)
                }
                return .ltx25
            }
            if repair?.operation == .performance { return .performance }
            if repair?.operation == .reframe { return .reframe }
            // The repair graph binds the bundled image-to-video transformer. Finishes need only its shared toolkit.
            if isServerlessPost, !isRefinement { return .fl2va }
            if let solar = request.solar {
                guard !isRefinement, execution.retainLatent != true else { throw SolarMode.invalid }
                return .solar(solar.mode)
            }
            if request.controls["41.unet_name"] == .string(NativeH3Shot.checkpoint) {
                if execution.preparingNativeInput == true { return .h3Encoder }
                return execution.conditioning == nil ? .nativeH3 : .h3Renderer
            }
            return try .h3(H3VideoVariant(graph: request.graph))
        }
    }

    var serverlessFileExtension: String {
        isServerlessPost && !isRefinement ? "mov" : "mp4"
    }

    mutating func prepareHubPost(_ plan: ServerlessPost, pins: [String: RenderHubFile]) throws -> JSONObject {
        guard plan.takeID == id, inputs == plan.inputs,
              plan.retainedPins.allSatisfy({ pins[$0.key] == $0.value }) else {
            throw StudioError.message("The selected repair or finish changed. Review its inputs again.")
        }
        var payload = try stageHubInputs(files: pins) { input in
            guard let row = plan.media.first(where: { $0.input == input }) else {
                throw StudioError.message("Review the frozen input for \(input.slot).")
            }
            let file = row.file
            if row.onHub {
                guard let pin = pins[file.sha256], pin.sha256 == file.sha256, pin.bytes == file.bytes else {
                    throw StudioError.message("Check the private upload for \(row.input.slot).")
                }
                return (file.path, pin.value)
            }
            guard try RunArtifacts.sha256(of: file.url) == file.sha256 else {
                throw StudioError.message("Restore the reviewed \(row.input.slot).")
            }
            return try (file.path, .object([
                "sha256": .string(file.sha256), "data": .string(Data(contentsOf: file.url).base64EncodedString()),
            ]))
        }
        if refineWithoutSpeed == true { payload["refine_without_speed"] = .bool(true) }
        if let digest = refinementSourceDigest { payload["parent_sha256"] = .string(digest) }
        return payload
    }
}

extension ServerlessPost {
    struct Price: Codable, Equatable {
        let hourlyRate: Double
        let seconds: TimeInterval
        let account: String
        var maximumExecutionCost: Double {
            hourlyRate * seconds / 3600
        }
    }

    struct Approval {
        let plan: ServerlessPost
        let price: Price

        func verify(
            _ take: TakeRecord, owner: String?, account: String, rate: Double,
            project: ProductionProject, sceneID: String
        ) throws {
            guard plan.takeID == take.id, plan.inputs == take.inputs,
                  price.account == account, price.hourlyRate == rate, price.seconds == H3VideoVariant.timeout,
                  plan.destination == nil || plan.destination?.namespace == owner else {
                throw StudioError.message("Review the current files, accounts and serverless price again.")
            }
            if take.isLTXTransfer || plan.ltxGraph != nil {
                guard take.isLTXTransfer, plan.ltxGraph == take.request.graph else {
                    throw StudioError.message("The LTX take changed. Review the inputs again.")
                }
                try take.verifyLTXSource(in: project, sceneID: sceneID)
            }
            if take.isRefinement {
                guard let parentID = take.parentTakeID else {
                    throw StudioError.message("Choose the original take to refine.")
                }
                try project.requireChosenTake(parentID, shotID: take.shotID, sceneID: sceneID)
                let parent = try project.take(sceneID: sceneID, shotID: take.shotID, id: parentID)
                try take.checkRefinementWorker()
                if take.refineWithoutSpeed == true {
                    guard parent.hasSpeedAdapter, let latent = parent.outputs.first(where: { $0.role == .latent }),
                          try parent.request.refinement(latent: latent, withoutSpeed: true).graph == take.request.graph
                    else {
                        throw StudioError.message("Review the original take and the partial refinement schedule again.")
                    }
                }
                guard let digest = parent.completedMovie?.digest, digest == take.refinementSourceDigest,
                      parent.outputs.first(where: { $0.role == .latent })?.digest == plan.media.first?.file.sha256
                else {
                    throw StudioError.message("Review the chosen source and its retained latent again.")
                }
            }
            if let finish = take.finish {
                if finish.upstreamFinishID != nil {
                    var resolved = take
                    try project.resolveFinishInput(&resolved, sceneID: sceneID)
                    guard finish.settings == .interpolate, finish.placementID == nil,
                          resolved.inputs == plan.inputs, resolved.request.graph == take.request.graph else {
                        throw StudioError.message(SceneFinish.missingUpscale)
                    }
                }
                try project.requireChosenTake(finish.sourceTakeID, shotID: take.shotID, sceneID: sceneID)
                if let id = finish.placementID {
                    let edit = try project.edit(for: sceneID)
                    let parent = try project.take(sceneID: sceneID, shotID: take.shotID, id: finish.sourceTakeID)
                    guard let frames = parent.playableOutput?.media?.frameCount,
                          let placement = edit.placements.first(where: { $0.placementID == id }),
                          placement.shotID == take.shotID, placement.finish(using: edit.sceneFinish) == finish.settings,
                          (placement.inFrame ?? 0) == finish.trim.lowerBound,
                          (placement.outFrameExclusive ?? frames) == finish.trim.upperBound else {
                        throw StudioError.message("The cut changed. Review the placement again.")
                    }
                }
            }
        }
    }
}
