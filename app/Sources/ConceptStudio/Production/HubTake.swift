import ConceptCore
import CryptoKit
import Foundation

extension ShotPlan {
    var supportsLTXQueue: Bool {
        routes.count(where: { $0.method != .textOnly }) <= 1 && routes.allSatisfy {
            $0.method == .textOnly || ($0.method == .adapter && $0.importedAdapterID != nil)
        }
    }
}

extension TakeRecord {
    /// Rebuild from the frozen facts so a different graph cannot incur a charge on the LTX worker.
    func ltxPayload(in directory: URL) throws -> JSONObject {
        guard request.renderModel == .ltx25, request.recipeID == .clip, !isServerlessPost,
              ShotPlan(routes: request.routes).supportsLTXQueue,
              execution.retainLatent != true, request.batchCount == 1, request.seed >= 0,
              !request.reviewedPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let canvas = ShotFrame.resolution(for: request) else {
            throw StudioError.message(ServerlessRenderRoute.unsupportedLTX)
        }
        let route = ServerlessRenderRoute.ltx25
        guard execution.modelRevisions?[route.repo] == route.revision else {
            throw StudioError.message("The LTX model revision changed. Prepare this shot again.")
        }
        let expected = try LTXClip.graph(
            id: id, prompt: request.reviewedPrompt, seed: request.seed, frames: request.expectedFrameCount,
            canvas: canvas, inputs: inputs, draft: request.ltxSingleStageDraft == true
        )
        guard request.graph == expected else {
            throw StudioError.message("The frozen LTX recipe changed. Prepare this shot again.")
        }
        var graph = H3CockpitGraph.Draft(request.graph)
        var assets = JSONObject()
        let endpoints = ShotFrameEndpoint.allCases.filter { request.branches.contains($0.branch) }
        let keys = inputs.filter { $0.socket != nil && $0.role != "adapter" }
        let adapters = inputs.filter { $0.role == "adapter" }
        let routes = request.routes.filter { $0.method == .adapter }
        guard adapters.count == routes.count else { throw StudioError.message(ServerlessRenderRoute.unsupportedLTX) }
        if let adapter = adapters.first, let selected = routes.first {
            try adapter.checkLTXIdentity(selected, in: directory)
            graph.set("adapter0", "lora_name", .string("conceptstudio/" + adapter.digest + ".safetensors"))
        }
        guard endpoints.count == keys.count, request.branches.count == keys.count,
              inputs.allSatisfy({ $0.socket != nil || $0.role == "plate" }) else {
            throw StudioError.message(ServerlessRenderRoute.unsupportedLTX)
        }
        for (endpoint, key) in zip(endpoints, keys) {
            let node = endpoint == .first ? "88" : "90"
            guard key.slot == endpoint.branch.rawValue, key.role == key.slot,
                  key.socket == .init(node: node, input: "image") else {
                throw StudioError.message("The LTX frame order changed. Check the keys in Staging.")
            }
            let data = try key.ltxPicture(in: directory)
            graph.set(node, "image", .string(key.digest + ".png"))
            assets[node] = .object(["sha256": .string(key.digest), "data": .string(data.base64EncodedString())])
        }
        return ["graph": .object(graph.nodes), "assets": .object(assets)]
    }

    /// Bind the exact imported commit, path and digest. A missing file never starts a publication.
    mutating func pinLTXIdentity(_ payload: JSONObject, hub: RenderHub) async throws -> JSONObject {
        guard let adapter = inputs.first(where: { $0.role == "adapter" }) else { return payload }
        guard let origin = adapter.hubSources?.first, origin.commit.wholeMatch(of: /[a-f0-9]{40}/) != nil else {
            throw StudioError.message(ServerlessRenderRoute.unsupportedLTX)
        }
        let pins = try await hub.resolve([adapter.digest], repositories: [], origins: [origin])
        guard let pin = pins[adapter.digest] else { throw StudioError.message(ServerlessRenderRoute.unsupportedLTX) }
        execution.hubFiles = pins
        var result = payload
        result["adapter"] = pin.value
        return result
    }

    var requiredRefPackDigests: Set<String> {
        var result = Set<String>()
        for input in inputs where input.socket != nil && input.role == "refpack" {
            if let layout = input.bundleLayout { result.formUnion(layout.parts.values.map(\.digest)) }
        }
        return result
    }

    var requiredHubDigests: Set<String> {
        requiredRefPackDigests.union(inputs.filter { $0.socket != nil && $0.role == "adapter" }.map(\.digest))
    }

    /// Match the staged names in the pod graph. The saved take never contains credentials or inline media.
    mutating func prepareHubTake(files: [String: RenderHubFile], directory: URL) throws -> JSONObject {
        var payload = try stageHubInputs(files: files) { input in
            guard let file = ReferenceAssetPaths.confinedURL(relativePath: input.retainedPath, in: directory),
                  let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size <= RunPodServerless.maxRequestBytes * 3 / 4,
                  try RunArtifacts.sha256(of: file) == input.digest else {
                throw StudioError.message("Restore \(input.slot) or reduce its size for serverless rendering.")
            }
            let name = input.digest + "." + file.pathExtension.lowercased()
            return try (name, .object([
                "sha256": .string(input.digest), "data": .string(Data(contentsOf: file).base64EncodedString()),
            ]))
        }
        if execution.retainLatent == true { payload["retain_latent"] = .bool(true) }
        return payload
    }

    mutating func stageHubInputs(
        files: [String: RenderHubFile], media: (TakeInput) throws -> (String, JSONValue)
    ) throws -> JSONObject {
        var draft = H3CockpitGraph.Draft(request.graph)
        var assets = JSONObject()
        var adapters = [JSONValue]()
        for index in inputs.indices {
            let input = inputs[index]
            guard let socket = input.socket else { continue }
            guard draft.value(socket) != nil else { throw StudioError.message("Missing socket for \(input.slot).") }
            let name: String
            switch input.role {
            case "adapter":
                guard let file = files[input.digest], file.sha256 == input.digest else {
                    throw StudioError.message("Check the Hub checkpoint for \(input.slot).")
                }
                name = "conceptstudio/\(input.digest).safetensors"
                assets[name] = file.value
                let strength = JSONValue.double(input.strength ?? 1)
                adapters.append(.object([
                    "name": .string(name), "active": .bool(true), "strength": strength, "clipStrength": strength,
                ]))
                inputs[index].checkpointVerified = true
            case "refpack":
                // A refinement reads the exact sections and per-window selection from the saved take.
                let sections = draft.value(.init(node: "35", input: "reference_sections"))?.stringValue
                guard isRefinement || !(sections ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw StudioError.message("Prepare the shared reference sections before serverless rendering.")
                }
                guard let layout = input.bundleLayout else {
                    throw StudioError.message("Freeze the scene with the selected RefPacks before rendering.")
                }
                var sources = JSONObject()
                for part in layout.parts.values {
                    guard let file = files[part.digest], file.sha256 == part.digest else {
                        throw StudioError.message("Check the Hub RefPack for \(input.slot).")
                    }
                    sources[part.digest] = file.value
                }
                name = "conceptstudio/\(input.digest).references.safetensors"
                var bundle: JSONObject = try [
                    "sha256": .string(input.digest), "sources": .object(sources),
                    "layout": JSONValue(parsing: JSONEncoder().encode(layout)),
                ]
                if let size = input.bundleBytes { bundle["bytes"] = .int(size) }
                assets[name] = .object(bundle)
                draft.set(socket, .string("refpack: " + name))
            default:
                let staged = try media(input)
                name = staged.0
                assets[name] = staged.1
                draft.set(socket, .string(name))
            }
            inputs[index].stagedName = name
        }
        if !adapters.isEmpty {
            let address = CockpitLoRAValues.rows
            for (socket, value) in try CockpitLoRAValues.couple(
                at: address, value: .array(adapters), previous: draft.value(address)
            ) {
                draft.set(socket, value)
            }
        }
        request.graph = try H3CockpitGraph.validatedRender(draft.nodes)
        execution.hubFiles = files
        return ["graph": .object(request.graph), "assets": .object(assets)]
    }
}

extension TakeInput {
    func checkLTXIdentity(_ route: ShotRoute, in directory: URL) throws {
        guard socket == .init(node: "adapter0", input: "lora_name"), slot == route.slug,
              strength == route.strength, route.strength.isFinite, route.strength >= 0,
              let id = route.importedAdapterID, id.uuidString == sourceID, checkpointVerified == true,
              let sources = hubSources, sources.count == 1, let source = sources.first,
              source.kind == .model, source.sha256 == digest, source.commit.wholeMatch(of: /[a-f0-9]{40}/) != nil,
              source.path.lowercased().hasSuffix(".safetensors"),
              let file = ReferenceAssetPaths.confinedURL(relativePath: retainedPath, in: directory),
              try RunArtifacts.sha256(of: file) == digest,
              try HubImportedAdapter.inspectAdapter(
                  file, metadata: [], sourceRepo: source.repo, sourcePath: source.path
              ).model == .ltx25 else {
            throw StudioError.message("Restore the selected LTX-2.5 identity checkpoint from its pinned Hub revision.")
        }
    }

    func ltxPicture(in directory: URL) throws -> Data {
        guard let url = ReferenceAssetPaths.confinedURL(relativePath: retainedPath, in: directory),
              url.pathExtension.lowercased() == "png",
              let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
            throw StudioError.message("Restore the prepared LTX key picture in Staging.")
        }
        guard size <= RunPodServerless.maxRequestBytes * 3 / 4 else {
            throw StudioError.message("This key exceeds the serverless limit. Reduce the picture or use a pod.")
        }
        let data = try Data(contentsOf: url)
        guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest else {
            throw StudioError.message("The prepared LTX key changed. Choose the frame again in Staging.")
        }
        return data
    }
}
