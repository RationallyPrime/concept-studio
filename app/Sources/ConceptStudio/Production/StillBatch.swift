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
    let input: TakeInput?
    let parent: Picture?
    let quote: ProductionOperationQuote
    var checkpoint = H3ImageGraph.checkpoint
    var steps = H3ImageGraph.steps
    var submittedAt: Date?
    var promptID: String?
    var pictures: [Picture] = []
    var gpuCost: Double?
    var completedAt: Date?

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
            source: source, prefix: "still-\(id.uuidString)"
        )
    }

    mutating func measureExecution(_ record: JSONObject) {
        var execution = TakeExecution(attemptID: id)
        execution.readHistory(record, outputNode: H3ImageGraph.outputNode)
        guard let start = execution.remoteStartedAt, let end = execution.remoteFinishedAt, end >= start else { return }
        gpuCost = end.timeIntervalSince(start) * quote.hourlyRate / 3600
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
        var plan = try plan(sceneID: scene.id, shot: shot, scene: scene)
        if reuseCast {
            let slugs = Set(batch.routes.map(\.slug))
            let wearers = Set(batch.routes.compactMap(\.wornBy))
            let other = plan.routes.filter { !slugs.contains($0.slug) }
            guard !other.contains(where: { $0.wornBy.map(wearers.contains) == true }) else {
                throw StudioError
                    .message("This character already wears another outfit. Review Cast & References first.")
            }
            _ = try resolvedRefPackSelection(for: batch.routes, verifyDigests: true)
            plan.routes = batch.routes + other
        }
        try plan.setSource(importFramePicture(picture.file(in: self)), for: .first)
        try savePlan(plan, sceneID: scene.id, shotID: shot.id)
    }
}

struct StillDraft: Equatable {
    var prompt = ""
    var width = 768
    var height = 1344
    var routes: [ShotRoute] = []
    var original: StillBatch.Picture?
    var count = 4

    func freeze(in project: ProductionProject, quote: ProductionOperationQuote?) throws -> StillBatch {
        var instruction = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instruction.isEmpty else { throw StudioError.message("Describe the picture or the change you want.") }
        try H3ImageGraph.validateSize(width: width, height: height)
        guard [1, 4].contains(count) else { throw StudioError.message("Choose one or four pictures.") }
        let needsRental = StudioError.message(
            "The inputs are ready. Review a managed H3 render pod in Compute. Nothing has been sent."
        )
        var assignments = routes
        let input: TakeInput?
        if let original {
            let parent = try project.stillBatch(original.batch)
            guard parent.pictures.contains(original), width == parent.width, height == parent.height else {
                throw StudioError.message("Select the original picture again to keep its full size.")
            }
            let originalFile = try original.file(in: project)
            guard quote != nil else { throw needsRental }
            assignments = parent.routes
            input = try project.retainTakeInput(
                originalFile, role: "picture", slot: "Original", sourceID: original.id, socket: nil
            )
        } else if !routes.isEmpty {
            guard routes.allSatisfy({ $0.method == .refpack && $0.buildID != nil }) else {
                throw StudioError.message("Choose a saved H3 RefPack build for each reference.")
            }
            if let issue = project.sharedOutfitIssues(in: routes).first { throw StudioError.message(issue) }
            let selection = try project.resolvedRefPackSelection(for: routes, verifyDigests: true, visualsOnly: true)
            let map = try ReferenceAssetSafetensors.previewSceneMap(entries: selection.entries, bundleName: "image")
            try Self.checkPictures(map, routes: routes)
            instruction = try Self.guidance(for: map, routes: routes) + instruction
            guard quote != nil else { throw needsRental }
            let frozen = try project.freezeRefPacks(selection, socket: nil)
            guard map.groups == frozen.map.groups else {
                throw StudioError.message("The selected references changed. Review the cast again.")
            }
            input = frozen.input
        } else {
            input = nil
        }
        guard let quote else { throw needsRental }
        let seed = Int.random(in: 0 ... 2_147_483_643)
        let batch = StillBatch(
            id: UUID(), created: Date(), prompt: instruction, width: width, height: height,
            seeds: (0 ..< count).map { seed + $0 }, routes: assignments, input: input,
            parent: original, quote: quote
        )
        _ = try batch.graph()
        return batch
    }

    /// People wear what their appearance says. Outfits chosen for the picture itself stay chosen.
    mutating func dress(in project: ProductionProject) {
        var plan = ShotPlan(routes: routes)
        let chosen = Set(routes.filter { project.wearer(of: $0) == nil }.map(\.slug))
        plan.dress(from: project.assets, keeping: chosen) { slug in
            let build = project.refPackBuilds(slug: slug).first { $0.artifact(for: .refpackVisual) != nil }
            return ShotRoute(slug: slug, buildID: build?.buildDirectory.lastPathComponent)
        }
        routes = plan.routes
    }

    /// Takes someone or something out. What an appearance put on them goes too.
    mutating func remove(_ asset: ProductionAsset, in project: ProductionProject) {
        if asset.wears == nil {
            var plan = ShotPlan(routes: routes)
            plan.assignOutfit(nil, to: asset.slug, assets: project.assets)
            routes = plan.routes
        }
        routes.removeAll { $0.slug == asset.slug }
        dress(in: project)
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

    static func guidance(for map: SceneReferenceMap, routes: [ShotRoute]) throws -> String {
        var lines: [String] = []
        for group in map.groups {
            if group.role == .outfit {
                guard let wearer = routes.first(where: { $0.slug == group.slug })?.wornBy,
                      let person = map.groups.first(where: { $0.slug == wearer && $0.role == .character }),
                      let number = person.subjectID else {
                    throw StudioError.message("Choose who wears \(group.name) before making a picture.")
                }
                lines.append(ShotPromptCompiler.outfitReference(tags: group.mediaTags, wearer: "<Subject \(number)>"))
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
