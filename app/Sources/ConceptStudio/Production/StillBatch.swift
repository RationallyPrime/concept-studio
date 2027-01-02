import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

/// A batch is one Comfy prompt. Each output keeps its own seed and digest, in SaveImage order.
struct StillBatch: Codable, Equatable, Identifiable {
    struct Picture: Codable, Equatable, Identifiable {
        let batch: UUID
        let index: Int
        let sha256: String

        var id: String {
            "\(batch.uuidString)/\(index)"
        }

        var path: String {
            "stills/\(id).png"
        }

        func file(in project: ProductionProject) throws -> URL {
            guard let url = ReferenceAssetPaths.confinedURL(relativePath: path, in: project.directory),
                  try RunArtifacts.sha256(of: url) == sha256 else {
                throw StudioError.message("Restore the original picture from this batch.")
            }
            return url
        }
    }

    let id: UUID
    let created: Date
    let prompt: String
    let width: Int
    let height: Int
    let seeds: [Int]
    let routes: [ShotRoute]
    var input: TakeInput?
    /// H3 Image adapters in load order, each with its strength and the exact file it came from.
    var adapters: [TakeInput]?
    let parent: Picture?
    let quote: ProductionOperationQuote?
    var checkpoint = H3ImageGraph.checkpoint
    var steps = H3ImageGraph.steps
    var submittedAt: Date?
    var promptID: String?
    var pictures: [Picture] = []
    var gpuCost: Double?
    var completedAt: Date?
    var renderEndpoint: RunPodServerless.Endpoint?
    var server: URL?
    var modelRevisions: [String: String]?
    var imageDigest: String?
    var approvedHourlyRate: Double?
    var serverlessDelayMS: Int?
    var serverlessExecutionMS: Int?
    var workerTiming: ServerlessMovie.Timing?
    var state: ComputeJob.State?
    var failure: String?
    var hubFiles: [String: RenderHubFile]?
    var costBasis: String?

    var isServerless: Bool {
        renderEndpoint != nil || server?.host == "api.runpod.ai"
    }

    var requiredRefPackDigests: Set<String> {
        guard parent == nil, let input, input.role == "refpack", let layout = input.bundleLayout else { return [] }
        return Set(layout.parts.values.map(\.digest))
    }

    mutating func recordServerlessExecution(_ status: RunPodServerless.Job?) {
        guard let status, status.isTerminal else { return }
        if let delay = status.delayMilliseconds, delay >= 0 { serverlessDelayMS = delay }
        if let execution = status.executionMilliseconds, execution >= 0 { serverlessExecutionMS = execution }
        guard let cost = status.executionCost(hourlyRate: approvedHourlyRate) else { return }
        gpuCost = cost
        costBasis = "Estimated from RunPod execution time. Excludes startup and idle charges."
    }

    /// Build the exact approved H3ImageGraph and staged asset payload for RunPod Serverless.
    mutating func prepareHubStills(files: [String: RenderHubFile], directory: URL) throws -> JSONObject {
        var assets = JSONObject()
        let stagedName: String?
        if let current = input {
            if parent != nil {
                guard let url = ReferenceAssetPaths.confinedURL(relativePath: current.retainedPath, in: directory),
                      url.pathExtension.lowercased() == "png",
                      let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                      try RunArtifacts.sha256(of: url) == current.digest else {
                    throw StudioError.message("Restore the original picture before editing.")
                }
                let data = try Data(contentsOf: url)
                let oriented = try MediaEditor.orientedImage(data)
                guard oriented.width == width, oriented.height == height else {
                    throw StudioError.message("Select the original picture again to keep its full size.")
                }
                let name = "\(current.digest).png"
                if let pinned = files[current.digest], pinned.sha256 == current.digest {
                    assets[name] = pinned.value
                } else {
                    guard size <= RunPodServerless.maxRequestBytes * 3 / 4 else {
                        throw StudioError.message("This picture exceeds the serverless request size limit.")
                    }
                    assets[name] = .object([
                        "sha256": .string(current.digest),
                        "data": .string(data.base64EncodedString()),
                    ])
                }
                stagedName = name
            } else {
                guard current.role == "refpack", let layout = current.bundleLayout else {
                    throw StudioError.message("Freeze the still-only RefPacks before rendering.")
                }
                var sources = JSONObject()
                for part in layout.parts.values {
                    guard let file = files[part.digest], file.sha256 == part.digest else {
                        throw StudioError.message("Check the Hub RefPack for \(current.slot).")
                    }
                    sources[part.digest] = file.value
                }
                let name = "conceptstudio/\(current.digest).references.safetensors"
                var bundle: JSONObject = try [
                    "sha256": .string(current.digest),
                    "sources": .object(sources),
                    "layout": JSONValue(parsing: JSONEncoder().encode(layout)),
                ]
                if let size = current.bundleBytes { bundle["bytes"] = .int(size) }
                assets[name] = .object(bundle)
                stagedName = name
            }
            input?.stagedName = stagedName
        } else {
            stagedName = nil
        }
        try stageAdapters(files: files, assets: &assets)
        let graph = try graph(stagedName: stagedName)
        let payload: JSONObject = ["graph": .object(graph), "assets": .object(assets)]
        try H3ImageGraph.validateSubmission(payload)
        hubFiles = files
        return payload
    }

    func graph(stagedName: String? = nil) throws -> JSONObject {
        let source: H3ImageGraph.Source
        if let input {
            let name = stagedName ?? URL(fileURLWithPath: input.retainedPath).lastPathComponent
            source = parent == nil ? .references(name) : .edit(name)
        } else {
            source = .text
        }
        return try H3ImageGraph.make(
            prompt: prompt, width: width, height: height, seeds: seeds,
            source: source, prefix: "still-\(id.uuidString)",
            adapters: (adapters ?? []).map { .init(name: $0.stillAdapterName, strength: $0.strength ?? 1) }
        )
    }

    mutating func measureExecution(_ record: JSONObject) {
        guard let rate = quote?.hourlyRate ?? approvedHourlyRate else { return }
        var execution = TakeExecution(attemptID: id)
        execution.readHistory(record, outputNode: H3ImageGraph.outputNode)
        guard let start = execution.remoteStartedAt, let end = execution.remoteFinishedAt, end >= start else { return }
        gpuCost = end.timeIntervalSince(start) * rate / 3600
    }

    func sourceURL(in project: ProductionProject) throws -> URL? {
        guard let input else { return nil }
        guard let url = ReferenceAssetPaths.confinedURL(relativePath: input.retainedPath, in: project.directory),
              try RunArtifacts.sha256(of: url) == input.digest else {
            throw StudioError.message("Restore the approved picture or frozen RefPack.")
        }
        return url
    }

    /// Called after the last file arrives. A failed or interrupted download never enters the gallery.
    mutating func collect(
        files: [CockpitComfyMovie], in project: ProductionProject,
        download: @Sendable (CockpitComfyMovie, URL) async throws -> Void
    ) async throws {
        guard files.count == seeds.count, Set(files.map(\.filename)).count == files.count,
              files.allSatisfy({ $0.filename.hasPrefix("still-\(id.uuidString)_") && $0.filename.hasSuffix(".png") })
        else {
            throw StudioError.message("Check this H3 Image batch on the original pod. The output list is incomplete.")
        }
        let folder = try project.stillFolder(id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var results: [Picture] = []
        for (index, file) in files.enumerated() {
            let url = folder.appendingPathComponent("\(index).png")
            let temp = folder.appendingPathComponent(".\(UUID().uuidString).png")
            defer { try? FileManager.default.removeItem(at: temp) }
            try await download(file, temp)
            let image = try MediaEditor.orientedImage(Data(contentsOf: temp))
            guard image.width == width, image.height == height else {
                throw StudioError.message("The downloaded picture does not match the requested size.")
            }
            let digest = try RunArtifacts.sha256(of: temp)
            if FileManager.default.fileExists(atPath: url.path) {
                guard try RunArtifacts.sha256(of: url) == digest else {
                    throw StudioError.message("The saved picture changed. Restore it before collecting the batch.")
                }
            } else {
                try FileManager.default.moveItem(at: temp, to: url)
            }
            results.append(Picture(batch: id, index: index, sha256: digest))
        }
        pictures = results
        completedAt = Date()
    }
}

extension ProductionProject {
    func stillFolder(_ id: UUID) throws -> URL {
        guard let folder = ReferenceAssetPaths.confinedURL(
            relativePath: "stills/\(id.uuidString)", in: directory, requireExisting: false
        ) else { throw StudioError.message("Restore the production’s pictures folder.") }
        return folder
    }

    func saveStills(_ batch: StillBatch) throws {
        let folder = try stillFolder(batch.id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try AtomicFile.write(JSONEncoder().encode(batch), to: folder.appendingPathComponent("receipt.json"))
    }

    func stillBatch(_ id: UUID) throws -> StillBatch {
        guard let url = ReferenceAssetPaths.confinedURL(
            relativePath: "stills/\(id.uuidString)/receipt.json", in: directory
        ) else { throw StudioError.message("Restore the picture receipt.") }
        let batch = try JSONDecoder().decode(StillBatch.self, from: Data(contentsOf: url))
        guard batch.id == id, batch.pictures.enumerated().allSatisfy({
            $0.element.batch == id && $0.element.index == $0.offset && batch.seeds.indices.contains($0.offset)
        }) else { throw StudioError.message("Check the picture receipt in this project.") }
        return batch
    }

    func stillGallery() throws -> [StillBatch] {
        let folder = directory.appendingPathComponent("stills")
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .compactMap { UUID(uuidString: $0) }.filter {
                FileManager.default
                    .fileExists(atPath: folder.appendingPathComponent($0.uuidString + "/receipt.json").path)
            }.map(stillBatch)
            .filter { !$0.pictures.isEmpty }.sorted { $0.created > $1.created }
    }

    func setFirstFrame(_ picture: StillBatch.Picture, scene: PrevisScene, shot: Shot, reuseCast: Bool) throws {
        try requireWritableScene(scene.id)
        let batch = try stillBatch(picture.batch)
        guard batch.pictures.contains(picture), scene.shots.contains(where: { $0.id == shot.id }) else {
            throw StudioError.message("Choose a saved picture and shot.")
        }
        guard !reuseCast || shot.model == .h3 else {
            throw StudioError.message("Set only the first frame. Reusing its RefPacks requires MiniMax H3.")
        }
        let original = try plan(sceneID: scene.id, shot: shot, scene: scene)
        var plan = original
        if reuseCast {
            // An H3 Image adapter works on pictures only, so the shot takes the RefPacks.
            let packs = batch.packRoutes
            let slugs = Set(packs.map(\.slug))
            let wearers = Set(packs.compactMap(\.wornBy))
            let other = plan.routes.filter { !slugs.contains($0.slug) }
            guard !other.contains(where: { $0.wornBy.map(wearers.contains) == true }) else {
                throw StudioError
                    .message("This character already wears another outfit. Review Cast & References first.")
            }
            _ = try resolvedRefPackSelection(for: packs, verifyDigests: true)
            let cast = Set((packs + other).map(\.slug))
            plan.routes = packs.map { $0.wornBy.map(cast.contains) == false ? $0.worn(by: nil) : $0 } + other
        }
        try plan.setSource(importFramePicture(picture.file(in: self)), for: .first)
        try savePlan(plan, replacing: original, for: shot, in: scene, as: "Set first frame")
    }
}

struct StillDraft: Equatable {
    var prompt = ""
    var width = 768
    var height = 1344
    var routes: [ShotRoute] = []
    var original: StillBatch.Picture?
    var count = 4

    func freeze(
        in project: ProductionProject,
        quote: ProductionOperationQuote?,
        serverless: Bool = false,
        training: StillTraining = .init()
    ) throws -> StillBatch {
        var instruction = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instruction.isEmpty else { throw StudioError.message("Describe the picture or the change you want.") }
        try H3ImageGraph.validateSize(width: width, height: height)
        guard [1, 4].contains(count) else { throw StudioError.message("Choose one or four pictures.") }
        let needsRental = StudioError.message(
            "The inputs are ready. Review a managed H3 render pod in Compute. Nothing has been sent."
        )
        let approvedTarget = serverless || quote != nil
        var assignments = routes
        let input: TakeInput?
        let packs = routes.filter { $0.method == .refpack }
        var adapters = try original == nil ? project.freezeStillAdapters(routes, training: training) : []
        if let original {
            let parent = try project.stillBatch(original.batch)
            guard parent.pictures.contains(original), width == parent.width, height == parent.height else {
                throw StudioError.message("Select the original picture again to keep its full size.")
            }
            let originalFile = try original.file(in: project)
            guard approvedTarget else { throw needsRental }
            assignments = parent.routes
            adapters = parent.adapters ?? []
            input = try project.retainTakeInput(
                originalFile, role: "picture", slot: "Original", sourceID: original.id, socket: nil
            )
        } else if !packs.isEmpty {
            guard packs.allSatisfy({ $0.buildID != nil }) else {
                throw StudioError.message("Choose a saved H3 RefPack build for each reference.")
            }
            let selection = try project.resolvedRefPackSelection(for: packs, verifyDigests: true, visualsOnly: true)
            let map = try ReferenceAssetSafetensors.previewSceneMap(entries: selection.entries, bundleName: "image")
            try Self.checkPictures(map, routes: packs)
            instruction = try Self.guidance(
                for: map, routes: packs, adapterNames: project.stillAdapterNames(routes, training: training)
            ) + instruction
            guard approvedTarget else { throw needsRental }
            let frozen = try project.freezeRefPacks(selection, socket: nil)
            guard map.groups == frozen.map.groups else {
                throw StudioError.message("The selected references changed. Review the cast again.")
            }
            input = frozen.input
        } else {
            input = nil
        }
        guard approvedTarget else { throw needsRental }
        if original == nil {
            instruction = project.introduceStillAdapters(routes, training: training, in: instruction)
        }
        let seed = Int.random(in: 0 ... 2_147_483_643)
        let batch = StillBatch(
            id: UUID(), created: Date(), prompt: instruction, width: width, height: height,
            seeds: (0 ..< count).map { seed + $0 }, routes: assignments, input: input,
            adapters: adapters.isEmpty ? nil : adapters, parent: original, quote: quote
        )
        _ = try batch.graph()
        return batch
    }

    static func checkPictures(_ map: SceneReferenceMap, routes: [ShotRoute]) throws {
        guard map.groups.count == routes.count, Set(map.groups.compactMap(\.slug)) == Set(routes.map(\.slug)) else {
            throw StudioError
                .message("Choose distinct visual RefPacks. A missing or duplicate source changed the cast.")
        }
        for group in map.groups where group.entryKinds.isEmpty || !group.entryKinds.allSatisfy({ $0 == .image }) {
            throw StudioError
                .message("Choose a still-only build for \(group.name) or use the clip or audio in a video shot.")
        }
    }

    /// `adapterNames` says what to call the people who come from an adapter and have no `<Subject>` number.
    static func guidance(
        for map: SceneReferenceMap, routes: [ShotRoute], adapterNames: [String: String] = [:]
    ) throws -> String {
        var lines: [String] = []
        for group in map.groups {
            if group.role == .outfit {
                let wearer = routes.first { $0.slug == group.slug }?.wornBy
                let person = map.groups.first { $0.slug == wearer && $0.role == .character }
                guard let name = person?.subjectID.map({ "<Subject \($0)>" })
                    ?? wearer.flatMap({ adapterNames[$0] }) else {
                    throw StudioError.message("Choose who wears \(group.name) before making a picture.")
                }
                lines.append(ShotPromptCompiler.outfitReference(tags: group.mediaTags, wearer: name))
            }
            let description = group.description.trimmingCharacters(in: .whitespacesAndNewlines)
            if !description.isEmpty {
                let tag = group.subjectID.map { "<Subject \($0)>" } ?? group.mediaTags.joined(separator: " and ")
                lines.append("\(tag) — \(description)")
            }
        }
        return lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
    }
}

extension StillDraft {
    /// A new picture has the film's shape.
    init(shape: ShotAspect) {
        take(shape)
    }

    mutating func take(_ shape: ShotAspect) {
        width = shape.stillCanvas.width
        height = shape.stillCanvas.height
    }
}
