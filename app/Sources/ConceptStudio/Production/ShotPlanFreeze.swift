import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

extension ProductionProject {
    @MainActor
    func freezeTakes(
        scene: PrevisScene,
        shot: Shot,
        plan: ShotPlan,
        catalog: ContentCatalog,
        adapterFolder: (UUID) throws -> URL
    ) async throws -> [TakeRecord] {
        guard scene.shots.contains(shot), ShotPlan.takeCountRange.contains(plan.takeCount),
              plan.fixedSeed.map({ $0 >= 0 }) ?? true else {
            throw StudioError.message("Choose a planned shot, 1–100 takes and a nonnegative seed.")
        }
        let prompt = try plan.renderPrompt(for: shot, sceneRevision: scene.revision)
        let issues = routeIssues(scene: scene, shot: shot, plan: plan, adapterFolder: adapterFolder)
        guard issues.isEmpty else { throw StudioError.message(issues.joined(separator: "\n")) }
        let graph = try ShotPlan.graph()
        _ = try plan.beatFrames(for: shot, graph: graph)
        let inputs = try freezeRoutes(plan.routes, adapterFolder: adapterFolder)
        let context = try renderContext(scene: scene, shot: shot, plan: plan)
        var renderScene = context.scene
        guard let index = renderScene.shots.firstIndex(where: { $0.id == shot.id }) else {
            throw StudioError.message("Choose a shot in this scene.")
        }
        let problems = ShotPromptCompiler.problems(prompt, scene: renderScene, referenceMap: context.references)
        guard problems.isEmpty else { throw StudioError.message(problems.joined(separator: "\n")) }
        // The exporter supplies media only; the recipe resolves the exact selected reference versions
        // and reviewed text. Never let the exporter's latest-by-slug catalog replace a frozen route.
        renderScene.shots[index].prompt = nil
        // This temporary package supplies visual guides only.
        renderScene.shots[index].dialogue = []
        renderScene.shots[index].scratchAudio = nil
        let guides = try await freezeGuides(scene: renderScene, shot: shot, branches: plan.branches, catalog: catalog)
        return try (0 ..< plan.takeCount).map { _ in
            let id = UUID()
            let seed = plan.fixedSeed ?? Int.random(in: 0 ... Int(Int32.max))
            let request = try plan.request(for: shot, id: id, seed: seed, inputs: inputs + guides, graph: graph)
            return TakeRecord(
                takeID: id,
                shotID: shot.id,
                sceneRevision: scene.revision,
                request: request,
                inputs: inputs + guides
            )
        }
    }

    @MainActor
    private func freezeGuides(
        scene: PrevisScene,
        shot: Shot,
        branches: Set<H3CockpitGraph.Branch>,
        catalog: ContentCatalog
    ) async throws -> [TakeInput] {
        var passes: Set<PassKind> = []
        let renderKeys = !branches.isDisjoint(with: [.startFrame, .endFrame])
        if branches.contains(.controlVideo) { passes.insert(.pose) }
        guard !passes.isEmpty || renderKeys else { return [] }
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        var inputs: [TakeInput] = []
        var plateFolder = PlateImages.folder(inProject: directory)
        if let plate = scene.plates.first(where: { $0.id == shot.plateID }) {
            // Composite from the retained photograph, including any calibrated auxiliary views.
            // A concurrent edit to the source must not change what the two keyframes see.
            let frozenPlates = temporary.appendingPathComponent("plates")
            try FileManager.default.createDirectory(at: frozenPlates, withIntermediateDirectories: true)
            for source in scene.plates where source.id == plate.id || (plate.match != nil && source.match != nil) {
                let url = try PlateImages.url(of: source, in: plateFolder)
                if source.id != plate.id, !FileManager.default.fileExists(atPath: url.path) { continue }
                let input = try retainTakeInput(url, role: "plate", slot: source.name, sourceID: source.id, socket: nil)
                inputs.append(input)
                let copy = frozenPlates.appendingPathComponent(source.file)
                if !FileManager.default.fileExists(atPath: copy.path) {
                    try FileManager.default.copyItem(at: directory.appendingPathComponent(input.retainedPath), to: copy)
                }
            }
            plateFolder = frozenPlates
        }
        let package = try await ShotExporter(catalog: catalog).export(
            scene: scene, shotID: shot.id,
            options: ExportOptions(passes: passes, plateFolder: plateFolder, renderKeys: renderKeys),
            to: FolderDestination(parent: temporary), progress: { _ in }
        )
        func retain(_ file: PackageFile?, branch: H3CockpitGraph.Branch, address: H3CockpitFieldAddress) throws {
            guard branches.contains(branch) else { return }
            guard let file else { throw StudioError.message("The blocking export lacks its \(branch.rawValue) input.") }
            let source = "\(scene.id)/\(shot.id)/revision-\(scene.revision)/\(file.path)"
            try inputs.append(retainTakeInput(
                package.url.appendingPathComponent(file.path),
                role: branch.rawValue,
                slot: branch.rawValue,
                sourceID: source,
                socket: address
            ))
        }
        let files = package.manifest.files
        let variant: PackageFile.Variant = shot.plateID == nil ? .clean : .composition
        try retain(
            files.first { $0.role == .guide && $0.position == .first && $0.variant == variant },
            branch: .startFrame,
            address: .init(node: "88", input: "image")
        )
        try retain(
            files.first { $0.role == .guide && $0.position == .last && $0.variant == variant },
            branch: .endFrame,
            address: .init(node: "90", input: "image")
        )
        try retain(
            files.first { $0.role == .control && $0.variant == .pose },
            branch: .controlVideo,
            address: .init(node: "100", input: "video")
        )
        return inputs
    }

    /// Retains the original computation and verifies referenced bytes without consulting current
    /// cast, library or plan records. Runtime compatibility is checked before dispatch.
    func replay(_ original: TakeRecord) throws -> TakeRecord {
        let id = UUID()
        var inputs = original.inputs
        for index in inputs.indices {
            guard let file = ReferenceAssetPaths.confinedURL(relativePath: inputs[index].retainedPath, in: directory),
                  try RunArtifacts.sha256(of: file) == inputs[index].digest else {
                throw StudioError.message("Restore the original \(inputs[index].slot) bytes before replay.")
            }
            inputs[index].stagedName = nil
        }
        var request = original.request
        var graph = H3CockpitGraph.Draft(request.graph)
        graph.set("15", "run_name", .string(id.uuidString))
        request.graph = graph.nodes
        request.submittedPath = nil
        request.submittedDigest = nil
        var take = TakeRecord(
            takeID: id,
            shotID: original.shotID,
            sceneRevision: original.sceneRevision,
            request: request,
            inputs: inputs
        )
        take.origin = "replay"
        take.parentTakeID = original.takeID
        return take
    }
}
