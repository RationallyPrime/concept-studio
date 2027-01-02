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

    /// RefPacks and adapters reach the worker through Hugging Face. Small pictures and clips travel inline.
    var readsPrivateHubFiles: Bool {
        !requiredHubDigests.isEmpty
    }

    var requiredHubDigests: Set<String> {
        requiredRefPackDigests.union(inputs.filter { $0.socket != nil && $0.role == "adapter" }.map(\.digest))
    }

    /// Match the staged names in the pod graph. The saved take never contains credentials or inline media.
    mutating func prepareHubTake(
        files: [String: RenderHubFile], directory: URL, transfers: [String: RenderHubFile] = [:]
    ) throws -> JSONObject {
        var payload = try stageHubInputs(files: files) { input in
            try ShotAnchor.checkPicture(input)
            if let pin = transfers[input.digest] {
                guard pin.sha256 == input.digest else { throw StudioError.message("The reviewed file changed.") }
                return (input.digest + "." + (input.retainedPath as NSString).pathExtension.lowercased(), pin.value)
            }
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
        if try serverlessVariant.isNative, NativeH3Speed(graph: .init(request.graph))?.reusesMiddleBlocks == true {
            payload["reuse"] = .bool(true)
        }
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

extension TakeRecord {
    /// Reserve space for the actual RefPack layout and queue policy before choosing direct transfers.
    func privateTakeFiles(
        in directory: URL, pins: [String: RenderHubFile]
    ) throws -> [RefPackPublishing.File] {
        let local = inputs.filter {
            $0.socket != nil && $0.role != "refpack" && ($0.role != "adapter" || pins[$0.digest] == nil)
        }
        guard !local.isEmpty else { return [] }
        var reserved = JSONValue.object(request.graph).pythonDumpsData().count
        for input in inputs {
            if let layout = input.bundleLayout { reserved += try JSONEncoder().encode(layout).count }
        }
        var remaining = ServerlessPost.inlineBudget(reserved: reserved)
        let files = try local.map { input -> (TakeInput, RefPackPublishing.File) in
            try ShotAnchor.checkPicture(input)
            guard let url = ReferenceAssetPaths.confinedURL(relativePath: input.retainedPath, in: directory),
                  let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 else {
                throw StudioError.message("Restore \(input.slot) before rendering.")
            }
            let ext = url.pathExtension.lowercased()
            let file = RefPackPublishing.File(
                url: url, path: input.digest + "." + ext, sha256: input.digest, bytes: size
            )
            return (input, file)
        }
        var chosen = Set<String>()
        var uploads = [RefPackPublishing.File]()
        for (input, file) in files.sorted(by: { $0.1.bytes < $1.1.bytes }) {
            guard chosen.insert(file.path).inserted else { continue }
            let encoded = (file.bytes + 2) / 3 * 4
            if input.role != "adapter", encoded <= remaining {
                remaining -= encoded
                continue
            }
            let ext = file.url.pathExtension.lowercased()
            let media = ShotAnchor.pictureExtensions.contains(ext) || ["mp4", "mov", "wav"].contains(ext)
            guard input.role == "adapter" ? ext == "safetensors" : media,
                  try RunArtifacts.sha256(of: file.url) == input.digest else {
                throw StudioError.message("Restore the original \(input.slot) before uploading it.")
            }
            uploads.append(file)
        }
        return uploads
    }
}

extension StudioSession {
    func serverlessPayload(
        for take: inout TakeRecord, project: ProductionProject, sceneID: String, hub: RenderHub,
        repositories: String, post: ServerlessPost.Approval?, access: HubRenderAccess, rate: Double
    ) async throws -> JSONObject {
        let payload: JSONObject
        if let post {
            try project.requireWritableScene(sceneID)
            try post.verify(
                take,
                owner: huggingFace.username,
                account: access.account,
                rate: rate,
                project: project,
                sceneID: sceneID
            )
            let pins = try await post.plan.pin(hub: hub, client: { hubClient() })
            if access.route == .ltx25 {
                let input = try take.ltxPayload(in: project.directory, pins: pins)
                payload = try await take.pinLTXIdentity(input, hub: hub, pins: pins)
            } else {
                payload = try take.prepareHubPost(post.plan, pins: pins)
            }
            take.cost.serverlessQuote = post.price
        } else if access.route.solarMode != nil {
            let transfers = try await stageLocalTakeFiles(
                take, directory: project.directory, pins: [:], hub: hub, account: access.account
            )
            payload = try take.solarPayload(directory: project.directory, transfers: transfers)
        } else if access.route == .ltx25 {
            let input = try take.ltxPayload(in: project.directory)
            payload = try await take.pinLTXIdentity(input, hub: hub)
        } else {
            if take.reveal != nil {
                guard let price = take.cost.serverlessQuote, price.account == access.account,
                      price.hourlyRate == rate, price.seconds >= access.route.timeout else {
                    throw StudioError.message("Review the reveal and the current Serverless price again.")
                }
            } else if take.operationTitle != nil {
                throw StudioError.message("Review this operation before sending it.")
            }
            let repos = repositories.split(whereSeparator: { $0.isWhitespace || $0 == "," }).map(String.init)
            var pins = try await hub.pin(&take, in: project, repositories: repos, allowLocalAdapters: true) {
                try await publishRefPacks($0, approved: access.publication)
            }
            if !access.route.isNative {
                take.request.graph = try take.request.draft(forGPU: "NVIDIA RTX PRO 6000 Blackwell Server Edition")
                    .nodes
            }
            let transfers = try await stageLocalTakeFiles(
                take, directory: project.directory, pins: pins, hub: hub, account: access.account
            )
            for digest in take.requiredHubDigests where pins[digest] == nil {
                pins[digest] = transfers[digest]
            }
            payload = try take.prepareHubTake(files: pins, directory: project.directory, transfers: transfers)
        }
        return payload
    }

    func stageLocalTakeFiles(
        _ take: TakeRecord, directory: URL, pins: [String: RenderHubFile], hub: RenderHub, account: String
    ) async throws -> [String: RenderHubFile] {
        let files = try take.privateTakeFiles(in: directory, pins: pins)
        guard !files.isEmpty else { return [:] }
        guard try await huggingFace.loadPublishingProfile() != nil else {
            let names = files.map { file in take.inputs.first { $0.digest == file.sha256 }?.slot ?? file.path }
            throw StudioError.message(
                "\(names.joined(separator: ", ")) can’t go straight to the worker, so it travels through "
                    + "your private Hugging Face storage. Nothing was sent. Sign in to Hugging Face in "
                    + "Set up filmmaking first."
            )
        }
        return try await stagePrivately(files, hub: hub, account: account) { file in
            take.inputs.first { $0.digest == file.sha256 }?.slot ?? file.path
        }
    }

    /// Ask, then put files that exist only on this Mac where the worker can read them.
    func stagePrivately(
        _ files: [RefPackPublishing.File], hub: RenderHub, account: String,
        label: (RefPackPublishing.File) -> String
    ) async throws -> [String: RenderHubFile] {
        guard let owner = try await huggingFace.loadPublishingProfile() else {
            throw StudioError.message("Sign in to Hugging Face to stage adapters and large guides privately.")
        }
        let repo = try RepoID(owner + "/conceptstudio-takes")
        let list = files.map { file in
            let size = ByteCountFormatter.string(fromByteCount: Int64(file.bytes), countStyle: .file)
            return "\(label(file)) (\(size))"
        }.joined(separator: "\n")
        let notice = "\(list)\n\nThese files stay in your private Hugging Face dataset \(repo.id). "
            + "They may contain recognisable people or voices. The worker may read them for this render. "
            + "Cancel to leave these files on this Mac without starting a render."
        guard await ask(.stageRenderFiles(notice)) == .confirm,
              huggingFace.username == owner else { throw CancellationError() }
        try requireServerlessAccount(account)
        let origins = try await RefPackPublishing.publishFiles(
            files, repo: repo, client: hubClient(), message: "Stage approved shot inputs"
        )
        let uploaded = try await hub.resolve(Set(files.map(\.sha256)), repositories: [], origins: origins)
        guard files.allSatisfy({ uploaded[$0.sha256]?.bytes == $0.bytes }) else {
            throw StudioError.message("Check the uploaded shot files before rendering.")
        }
        return uploaded
    }
}
