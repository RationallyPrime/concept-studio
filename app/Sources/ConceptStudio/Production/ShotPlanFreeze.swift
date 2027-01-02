import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

extension ProductionProject {
    @MainActor
    func freezeTake(
        scene: PrevisScene,
        shot: Shot,
        plan: ShotPlan,
        catalog: ContentCatalog,
        runNamer: TakeRunNamer? = nil,
        writePrompts: ShotPromptWriter.Write? = nil,
        adapterFolder: (UUID) throws -> URL
    ) async throws -> TakeRecord {
        try requireWritableScene(scene.id)
        guard scene.shots.contains(shot), plan.fixedSeed.map({ $0 >= 0 }) ?? true else {
            throw StudioError.message("Choose a planned shot and a nonnegative seed.")
        }
        try plan.requireSolarBlocking(shot, in: scene)
        let plan = plan.resolvingBlocking(for: shot, in: scene)
        let prompt = try plan.renderPrompt(for: shot, sceneRevision: scene.revision)
        let issues = routeIssues(scene: scene, shot: shot, plan: plan, adapterFolder: adapterFolder)
        guard issues.isEmpty else { throw StudioError.message(issues.joined(separator: "\n")) }
        guard plan.hasValidDuration(for: shot) else { throw StudioError.message(ShotPlan.durationError(for: shot)) }
        let inputs = try freezeRoutes(plan.routes, model: shot.model, adapterFolder: adapterFolder)
        let context = try renderContext(
            scene: scene, shot: shot, plan: plan, videoLatentLimit: FrameGrid.videoLatents(for: shot.frameCount)
        )
        let cast = try castDigest(scene: scene, plan: plan, references: context.references)
        let renderScene = try sceneForGuides(context.scene, shot: shot)
        let guides = try await freezeGuides(scene: renderScene, shot: shot, plan: plan, catalog: catalog)
        let id = UUID(), seed = plan.fixedSeed ?? Int.random(in: 0 ... Int(Int32.max))
        let request: TakeRequest
        let namingText: String
        var revisions: [String: String]?
        if shot.model == .h3, plan.usesSolar {
            let text = plan.withCast(prompt.text, prompt: prompt, wardrobe: wardrobe(
                for: plan, prompt: prompt, references: context.references
            )).joined(separator: "\n")
            request = try plan.solarRequest(shot, seed: seed, text: text)
            namingText = text
        } else if shot.model == .ltx25 {
            guard let row = ModelTable.shared.row(id: shot.model.rawValue), let revision = row.source.revision else {
                throw StudioError.message("Check the LTX-2.5 model inventory.")
            }
            request = try plan.ltxRequest(for: shot, id: id, seed: seed, inputs: inputs + guides)
            revisions = [row.modelRef: revision]
            namingText = request.reviewedPrompt
        } else {
            let graph = try ShotPlan.graph()
            let overrides = try plan.checkedGenerationOverrides(in: graph)
            let problems = ShotPromptCompiler.referenceTagProblems(prompt, referenceMap: context.references)
            guard problems.isEmpty else { throw StudioError.message(problems.joined(separator: "\n")) }
            let wardrobe = wardrobe(for: plan, prompt: prompt, references: context.references)
            let draft = try await plan.writeTakePrompts(
                for: shot, scene: context.scene, catalog: catalog, graph: graph, references: context.references,
                sceneText: plan.withCast(prompt.text, prompt: prompt, wardrobe: wardrobe).joined(separator: "\n"),
                write: writePrompts, sections: plan.unwrittenClipSections(prompt, references: context.references)
            )
            var built = try plan.request(
                for: shot, id: id, seed: seed, inputs: inputs + guides, graph: graph,
                wardrobe: wardrobe, written: draft.written, referenceMap: context.references,
                windowTiming: draft.timing, refPackWindows: draft.refPackWindows
            )
            built.promptRewriteFailed = writePrompts.map { _ in draft.written == nil }
            if let leftOut = draft.written?.leftOut, !leftOut.isEmpty { built.promptLeftOut = leftOut }
            request = built
            func field(_ input: String) -> String {
                let address = H3CockpitFieldAddress(node: "35", input: input)
                return graph.value(at: address, overrides: overrides)?.stringValue ?? ""
            }
            namingText = """
            Style: \(field("style"))
            Shot: \(prompt.text)
            Soundscape: \(field("soundscape"))
            Music: \(field("music"))
            """
        }
        var take = TakeRecord(
            takeID: id, shotID: shot.id, sceneRevision: scene.revision,
            request: request, inputs: inputs + guides
        )
        take.setup = scene.pinnedBlocking(for: shot.id)
            .map { .init(shot: shot, blocking: $0, plan: plan, cast: cast) }
        take.appearances = appearances(for: plan.routes)
        take.cues = try shot.cues(in: scene, sending: take.sentGuide, drawnFrom: renderScene, catalog: catalog)
        take.execution.modelRevisions = revisions
        if let name = plan.runName, !name.isEmpty {
            take.runName = name
        } else {
            take.runName = await runNamer?.name(for: namingText) ?? ""
        }
        try Task.checkCancellation()
        take.runNumber = try plan.runNumber(after: takes(sceneID: scene.id, shotID: shot.id))
        return take
    }

    private func sceneForGuides(_ scene: PrevisScene, shot: Shot) throws -> PrevisScene {
        var renderScene = scene
        guard let index = renderScene.shots.firstIndex(where: { $0.id == shot.id }) else {
            throw StudioError.message("Choose a shot in this scene.")
        }
        // The exporter supplies media only; the recipe resolves the exact selected reference versions
        // and reviewed text. Never let the exporter's latest-by-slug catalog replace a frozen route.
        renderScene.shots[index].prompt = nil
        // This temporary package supplies visual guides only.
        renderScene.shots[index].dialogue = []
        renderScene.shots[index].scratchAudio = nil
        return renderScene
    }

    @MainActor
    private func freezeGuides(
        scene: PrevisScene,
        shot: Shot,
        plan: ShotPlan,
        catalog: ContentCatalog
    ) async throws -> [TakeInput] {
        let endpoints = ShotFrameEndpoint.allCases
        let renderKeys = endpoints.contains { plan.source(for: $0) == .blockout }
        if plan.restyle != nil, shot.model != .h3 || plan.branches.contains(.controlVideo) {
            throw StudioError.message("Use H3 with the Restyle guide alone or remove that guide in Staging.")
        }
        let follow = shot.model == .h3 && plan.branches.contains(.controlVideo)
        let layout = !plan.usesSolar && plan.blockingGuide == .layout
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }

        var inputs: [TakeInput] = []
        if let source = plan.restyle {
            try await inputs.append(source.guide(
                project: self, sceneID: scene.id, frames: shot.frameCount, temporary: temporary
            ))
        }
        var package: ExportedPackage?
        if renderKeys || follow {
            package = try await exportBlocking(
                scene: scene, shot: shot, catalog: catalog, temporary: temporary,
                passes: follow ? [plan.usesSolar ? .clean : layout ? .layout : .pose] : [],
                renderKeys: renderKeys, inputs: &inputs
            )
        }
        func retainExport(_ file: PackageFile?, branch: H3CockpitGraph.Branch, socket: H3CockpitFieldAddress) throws {
            guard let file, let package else {
                throw StudioError.message("The blocking export lacks its \(branch.rawValue) input.")
            }
            try inputs.append(retainTakeInput(
                package.url.appendingPathComponent(file.path), role: branch.rawValue, slot: branch.rawValue,
                sourceID: "\(scene.id)/\(shot.id)/revision-\(scene.revision)/\(file.path)", socket: socket
            ))
        }
        let files = package?.manifest.files ?? []
        let variant: PackageFile.Variant = shot.plateID == nil ? .clean : .composition
        for endpoint in endpoints {
            let source = plan.source(for: endpoint)
            let branch = endpoint.branch
            let socket = H3CockpitFieldAddress(node: endpoint == .first ? "88" : "90", input: "image")
            if source == .blockout {
                let position: PackageFile.Position = endpoint == .first ? .first : .last
                try retainExport(
                    files.first { $0.role == .guide && $0.position == position && $0.variant == variant },
                    branch: branch, socket: socket
                )
            } else if let frame = try await externalFrame(source, scene: scene, shot: shot) {
                try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
                let file = temporary.appendingPathComponent("\(branch.rawValue).png")
                try StillWriter.writePNG(frame.image, to: file)
                try inputs.append(retainTakeInput(
                    file, role: branch.rawValue, slot: branch.rawValue, sourceID: frame.sourceID, socket: socket
                ))
            }
        }
        if follow {
            guard !layout || package?.hasLayoutBoxes == true else {
                throw StudioError
                    .message("No actor is visible in the layout. Stage someone in view or turn Follow off.")
            }
            try retainExport(
                files.first {
                    if plan.usesSolar { return $0.role == .reference && $0.variant == .clean }
                    return $0.role == .control && $0.variant == (layout ? .layout : .pose)
                },
                branch: .controlVideo, socket: .init(node: "100", input: "video")
            )
        }
        if shot.model == .h3, let guide = plan.timedGuide {
            try guide.verify(in: self, shot: shot, plan: plan)
            inputs += guide.inputs
        }
        return inputs
    }

    @MainActor
    private func exportBlocking(
        scene: PrevisScene, shot: Shot, catalog: ContentCatalog, temporary: URL,
        passes: Set<PassKind>, renderKeys: Bool, inputs: inout [TakeInput]
    ) async throws -> ExportedPackage {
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
        return try await ShotExporter(catalog: catalog).export(
            scene: scene, shotID: shot.id,
            options: ExportOptions(passes: passes, plateFolder: plateFolder, renderKeys: renderKeys),
            to: FolderDestination(parent: temporary), progress: { _ in }
        )
    }

    /// Retains the original computation and verifies referenced bytes without consulting current
    /// cast, library or plan records. Runtime compatibility is checked before dispatch.
    func replay(_ original: TakeRecord) throws -> TakeRecord {
        guard !original.isRefinement else {
            throw StudioError.message("Choose the original take and review its serverless refinement again.")
        }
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
        if request.renderModel == .ltx25 {
            graph.set("71", "filename_prefix", .string("ConceptStudio/" + id.uuidString))
        } else if request.solar == nil {
            graph.set("15", "run_name", .string(id.uuidString))
        }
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
        take.execution.modelRevisions = original.execution.modelRevisions
        take.origin = "replay"
        take.setup = original.setup
        take.appearances = original.appearances
        take.cues = original.cues
        take.parentTakeID = original.takeID
        return take
    }
}

@MainActor
private extension ShotPlan {
    func checkedGenerationOverrides(in graph: H3CockpitGraph) throws -> H3CockpitGraph.Overrides {
        let values = generationOverrides
        try H3CockpitGraph.checkStockSampling(sage: branches.contains(.sageAttention)) {
            graph.value(at: $0, overrides: values)
        }
        return values
    }

    func writeTakePrompts(
        for shot: Shot,
        scene: PrevisScene,
        catalog: ContentCatalog,
        graph: H3CockpitGraph,
        references: ShotReferenceMap?,
        sceneText: String,
        write: ShotPromptWriter.Write?,
        sections: [String]
    ) async throws
        -> (timing: ShotWindowTiming, written: ShotPromptWriter.Written?, refPackWindows: [TakeRefPackWindow]?) {
        let timing = try promptTiming(for: shot)
        func field(_ node: String, _ input: String) -> JSONValue? {
            graph.value(at: .init(node: node, input: input), overrides: overrides)
        }
        let style = field("35", "style")?.stringValue ?? ""
        let soundscape = field("35", "soundscape")?.stringValue ?? ""
        let music = field("35", "music")?.stringValue ?? ""
        let commonTags = [style, soundscape, music].filter { !$0.isEmpty }.joined(separator: "\n")
        let stagger = field("27", "continuity.stagger")?.boolValue ?? true
        let structuredReferences = (references?.groups ?? []).map {
            // A description belongs in the definitions, so it goes along only when the writer is asked for those.
            ShotPromptWriter.Reference(
                role: $0.role, name: $0.name, tags: $0.windowLabels,
                description: sections.isEmpty ? "" : $0.description, videos: $0.videos
            )
        }
        var promptFacts: PromptFacts?
        let hasSceneFacts = shot.hasBlocking(in: scene) || !shot.dialogue.isEmpty
            || !shot.notes.description.isEmpty || !shot.notes.sound.isEmpty || !shot.notes.music.isEmpty
        if write != nil, hasSceneFacts {
            var compiled = try ShotPromptCompiler.facts(
                scene: scene, shotID: shot.id, catalog: catalog, referenceMap: references
            )
            // Shared RefPack descriptions travel once in 35.reference_sections; keep them out of action beats.
            for index in compiled.references.indices {
                compiled.references[index].description = ""
            }
            promptFacts = compiled
        }
        let isClip = timing.beatFrames.count == 1
        let input = ShotPromptWriter.Input(
            scene: sceneText,
            beatFrames: timing.beatFrames,
            windowSeconds: timing.windowSeconds,
            handOverSeconds: timing.handOverSeconds,
            continuity: isClip ? .clip : .oneTake,
            style: style,
            soundscape: soundscape,
            music: music,
            references: structuredReferences,
            facts: promptFacts,
            sections: sections
        )
        let written: ShotPromptWriter.Written?
        var promptError: (any Error)?
        do {
            written = try await write?(input)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            promptError = error
            written = nil
        }
        let failure = sections.isEmpty ? ShotPromptWriter.longTakeFailure : ShotPromptWriter.clipFailure
        guard isClip && sections.isEmpty || written?.prompts.count == timing.beatFrames.count else {
            if let promptError {
                let cause = StudioSession.describePromptError(promptError)
                throw StudioError.message("\(failure) \(cause)")
            }
            throw StudioError.message(failure)
        }
        guard let references else { return (timing, written, nil) }
        let canvas = try ShotFrame(shot: shot, plan: self).resolution()
        let windows = Self.refPackWindows(
            references, prompts: isClip ? [""] : (written?.prompts ?? []).map { $0 + "\n" + commonTags },
            timing: timing, canvas: canvas, stagger: stagger
        )
        return (timing, written, windows)
    }
}
