import ConceptCore
import Foundation

extension TakeRecord {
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
