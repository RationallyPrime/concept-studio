import AppKit
import ConceptCore
@testable import ConceptStudio
import PrevisCore
import ShotsMedia
import Testing

extension PreviewRenderTests {
    /// The same local project populates the launcher, production home, shot, comparison, edit, cast and scene sheet.
    @Test func renderProductionBoards() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let folder = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        var adapter = try await DemoProject.create(at: folder.appendingPathComponent("NORA7"))
        for image in adapter.images.prefix(19) {
            let name = image.url.deletingPathExtension().lastPathComponent
            try await adapter.saveCaption(
                id: image.id,
                text: "NORA7, " + (DemoProject.preparedCaptions[name] ?? name),
                final: true
            )
        }
        var project = try await Self.populatedPreviewProject(
            at: folder.appendingPathComponent("City Lights"),
            images: adapter.images
        )
        let library = makeLocalAdapterLibrary(in: folder)
        let session = StudioSession(
            preferences: preferences,
            secrets: MemorySecretStore(),
            adapterLibrary: library,
            computeURL: folder.appendingPathComponent("compute.json")
        )
        try Self.linkPreviewAdapters(in: &project, adapter: adapter, library: library)
        session.production = project
        session.workspace = .production(project.id)
        session.castSelection = project.assets.first?.id
        let original = NSApplication.shared.appearance
        defer { NSApplication.shared.appearance = original }
        let env = ProcessInfo.processInfo.environment
        let output =
            URL(fileURLWithPath: env["CONCEPTSTUDIO_PREVIEW_OUTPUT"] ?? "/tmp/conceptstudio-offscreen-previews")
        let filter = Set((env["CONCEPTSTUDIO_PREVIEW_SCREENS"] ?? "").split(separator: ",").map(String.init))
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        var captures: [[String: String]] = []
        try await captureWorkspace(
            project: project,
            session: session,
            output: output,
            filter: filter,
            captures: &captures
        )
        try await captureTakeReview(
            project: project,
            session: session,
            output: output,
            filter: filter,
            captures: &captures
        )
        try await captureProductionLauncher(
            project: project,
            session: session,
            output: output,
            filter: filter,
            captures: &captures
        )
        try await captureProductionTraining(
            session: session,
            adapter: adapter,
            output: output,
            filter: filter,
            captures: &captures
        )
        try await captureIdleCompute(session: session, output: output, filter: filter, captures: &captures)
        print("Production board previews: \(captures.count) PNGs in \(output.path)")
    }

    static func linkPreviewAdapters(
        in project: inout ProductionProject,
        adapter: StudioProject,
        library: AdapterLibrary
    ) throws {
        let runID = "nora-preview"
        let results = adapter.directory.appendingPathComponent("results/" + runID)
        try FileManager.default.createDirectory(at: results, withIntermediateDirectories: true)
        let file = results.appendingPathComponent("checkpoint_003000.safetensors")
        let bytes = Data("Preview checkpoint receipt".utf8)
        try bytes.write(to: file)
        let checkpoint = try RunFile(
            path: file.lastPathComponent,
            size: bytes.count,
            sha256: RunArtifacts.sha256(of: file)
        )
        let result = TrainingResult(
            runID: runID,
            outputRepo: "",
            destination: .download,
            volumeID: "fixture",
            state: .saved(folder: results.path)
        )
        let now = Date()
        let run = TrainingRun(
            runID: runID,
            trainer: "aitoolkit",
            datasetRepo: "preview",
            datasetContainsVideo: false,
            itemCount: adapter.images.count,
            paramsJSON: JSONValue.object([
                "rank": .int(32), "base_model": .string(GPUWorkspace.h3BaseModel),
            ]).pythonDumpsData(),
            volumeID: "fixture",
            startedAt: now.addingTimeInterval(-3480),
            updatedAt: now,
            result: result,
            checkpoints: [checkpoint],
            estimatedGPUCostUSD: 2.61,
            localFolder: results.path,
            retrievedCheckpoint: checkpoint,
            podSpendAtStart: 0
        )
        var history = ProjectTrainingRecord(results: [result])
        history.runs = [run]
        try history.save(to: adapter.directory)
        var person = try #require(project.assets.first)
        let personID = try library.register(adapter.directory).id
        try library.saveStep(.review, for: personID)
        person.adapterID = personID
        try project.storeAsset(person)
        if var coatAsset = project.assets.first(where: { $0.name == "Rust coat" }) {
            let coat = try StudioProject
                .create(at: project.directory.deletingLastPathComponent().appendingPathComponent("Rust coat"))
            var job = coat.job
            job.concepts = try [Concept(trigger: "RUST COAT", classNoun: "outfit", targetConcept: .object)]
            try job.save(to: coat.jobURL)
            for image in adapter.images.prefix(6) {
                try FileManager.default.copyItem(
                    at: image.url,
                    to: coat.imagesDirectory.appendingPathComponent(image.id)
                )
            }
            let coatID = try library.register(coat.directory).id
            coatAsset.adapterID = coatID
            try project.storeAsset(coatAsset)
        }
        for scene in project.scenes {
            for shot in person.usedShots(in: scene) {
                var plan = try project.plan(sceneID: scene.id, shot: shot)
                if let i = plan.routes.firstIndex(where: { $0.slug == person.slug }) {
                    plan.routes[i] = ShotRoute(
                        slug: person.slug,
                        method: .adapter,
                        runID: runID,
                        checkpoint: checkpoint.path
                    )
                }
                try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
            }
        }
    }

    private func captureWorkspace(
        project: ProductionProject,
        session: StudioSession,
        output: URL,
        filter: Set<String>,
        captures: inout [[String: String]]
    ) async throws {
        let scene = try #require(project.scenes.first { $0.name == "Rooftop scene" })
        try await capture(
            "production-home",
            view: StudioRootView(session: session),
            output: output,
            filter: filter,
            captures: &captures,
            settleFor: .milliseconds(500)
        )
        try await capture(
            "production-film", view: FilmSheet(session: session, project: project), output: output, filter: filter,
            captures: &captures, settleFor: .seconds(2)
        )
        session.openScene(scene.id, shotID: scene.shots[1].id)
        let screens: [(ShotStep, String)] = [
            (.setup, "production-shot"), (.cast, "production-shot-cast"),
            (.staging, "production-shot-staging"), (.takes, "production-shot-takes"),
        ]
        for (step, screen) in screens {
            session.showShotStep(step)
            try await capture(
                screen, view: StudioRootView(session: session), output: output, filter: filter,
                captures: &captures, settleFor: .milliseconds(600)
            )
        }
        session.openScene(scene.id, shotID: scene.shots[2].id, edit: true)
        try await capture(
            "production-edit",
            view: StudioRootView(session: session),
            output: output,
            filter: filter,
            captures: &captures,
            settleFor: .seconds(1)
        )
        try await captureScreenplay(
            project: project, session: session, output: output, filter: filter, captures: &captures
        )
        session.selectCast()
        try await capture(
            "production-cast",
            view: StudioRootView(session: session),
            output: output,
            filter: filter,
            captures: &captures,
            settleFor: .milliseconds(600)
        )
        try await captureProductionNewScene(project: project, output: output, filter: filter, captures: &captures)
        try await captureUseInFilm(output: output, filter: filter, captures: &captures)
    }

    static func populatedPreviewProject(at root: URL, images: [ProjectImage]) async throws -> ProductionProject {
        var project = try ProductionProject.create(at: root, name: "City Lights")
        func photo(_ name: String) throws -> URL {
            try #require(images.first { $0.url.deletingPathExtension().lastPathComponent == name }?.url)
        }
        let entries: [(String, ReferenceAssetRole, [String])] = [
            ("NORA7", .character, ["window", "over-shoulder", "looking-down", "brick-wall"]),
            ("Burgundy turtleneck", .outfit, ["window"]), ("Rust coat", .outfit, ["street"]),
            ("Rooftop", .location, ["rooftop"]), ("Library", .location, ["library"]),
            ("Dusk grade", .style, ["sunset"]),
        ]
        for (name, role, pictures) in entries {
            var asset = project.newAsset(name: name, role: role)
            asset.description = name
            try project.storeAsset(asset)
            try project.addPictures(pictures.map { try photo($0) }, cuts: [:], to: asset.id)
        }
        let lineups = [
            ("Rooftop scene", ["Street", "Arrival", "Railing", "Look back", "Café window", "Library", "Morning"]),
            ("Morning after", ["Kitchen", "Breakfast", "Café window", "Window"]),
            ("The station", ["Tracks", "The train", "Concourse", "Platform", "Departure"]),
        ]
        let person = try #require(project.assets.first)
        for (name, names) in lineups {
            var scene = try project.createScene(named: name)
            let template = scene.shots[0]
            scene.shots = names.enumerated().map { index, name in
                var shot = template
                shot.id = UUID().uuidString
                shot.name = name
                shot.canvas = ShotCanvas(width: 1024, height: 576)
                if scene.name != "The station", name != "Café window" {
                    shot.referenceAssetSlugs = index == 1 ? [
                        person.slug,
                        project.assets[1].slug,
                        project.assets[3].slug,
                    ]
                        : [person.slug]
                    shot.prompt = ShotPrompt(
                        text: "NORA7, wearing Burgundy turtleneck, walks onto Rooftop as the city lights come on.",
                        sceneRevision: scene.revision,
                        writtenBy: "template"
                    )
                }
                return shot
            }
            try ShotsDocumentFile.save(
                .init(version: ShotsDocument.currentVersion, scenes: [scene]),
                to: project.shotsURL(for: scene.id)
            )
            try project.reloadScenes()
            for shot in scene.shots where scene.name != "The station" {
                try project.addToScene(shotID: shot.id, sceneID: scene.id)
                let plan = try project.plan(sceneID: scene.id, shot: shot)
                try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
                for (index, source) in Self.movies(for: shot.name).enumerated() {
                    let take = try await Self.previewTake(
                        in: project,
                        scene: scene,
                        shot: shot,
                        image: photo(source),
                        number: index + 1
                    )
                    if index == 0 {
                        try await project.commitChoice(project.prepareChoice(
                            sceneID: scene.id,
                            shotID: shot.id,
                            takeID: take.id
                        ))
                    }
                }
            }
        }
        return project
    }

    private static func movies(for shot: String) -> [String] {
        switch shot {
        case "Arrival": ["rooftop", "over-shoulder", "looking-down"]
        case "Street": ["street"]
        case "Railing": ["sunset"]
        case "Look back": ["over-shoulder"]
        case "Morning", "Window": ["window"]
        case "Breakfast", "Kitchen": ["kitchen"]
        default: []
        }
    }

    static func previewTake(
        in project: ProductionProject,
        scene: PrevisScene,
        shot: Shot,
        image: URL,
        number: Int
    ) async throws -> TakeRecord {
        let id = UUID()
        let folder = try project.takeFolder(sceneID: scene.id, shotID: shot.id, id: id)
            .appendingPathComponent("outputs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let movie = folder.appendingPathComponent("take.mp4")
        // An externally prepared contact-sheet clip supports machines without a hardware encoder.
        if let clips = ProcessInfo.processInfo.environment["CONCEPTSTUDIO_PREVIEW_MOVIES"] {
            let name = image.deletingPathExtension().lastPathComponent
            try FileManager.default.copyItem(
                at: URL(fileURLWithPath: clips).appendingPathComponent(name + ".mp4"),
                to: movie
            )
        } else {
            try await SFaceClipFixture.write(MediaEditor.orientedImage(Data(contentsOf: image)), to: movie)
        }
        let media = try await TakeMedia.measure(movie)
        var request = TakeRequest(
            recipeID: .clip,
            seed: 4210 + number,
            expectedFrameCount: media.frameCount,
            graph: [:]
        )
        request.reviewedPrompt = shot.prompt?.text ?? ""
        var take = TakeRecord(takeID: id, shotID: shot.id, sceneRevision: scene.revision, request: request, inputs: [])
        take.execution.state = .done
        let date = Date().addingTimeInterval(number == 1 ? -86400 : -240)
        take.execution.queuedAt = date.addingTimeInterval(-30)
        take.outputs = try [TakeOutput(
            server: .init(filename: "take.mp4", subfolder: "", type: "output"),
            role: .playable,
            relativePath: ComputeJobRequest.relative(
                movie,
                within: project.directory
            ),
            format: "mp4",
            byteCount: Data(contentsOf: movie).count,
            digest: RunArtifacts.sha256(of: movie),
            downloadedAt: date,
            media: media
        )]
        try project.saveTake(take, sceneID: scene.id)
        await ProductionMovieFixture.prewarmPoster(
            for: movie,
            from: image.deletingPathExtension().lastPathComponent,
            media: media
        )
        return take
    }
}
