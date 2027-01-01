import AppKit
import ConceptCore
@testable import ConceptStudio
import PrevisCore
@testable import ShotsMedia
import SwiftUI
import Testing

extension PreviewRenderTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CONCEPTSTUDIO_MANUAL"] == "1"))
    func manualScreens() async throws {
        let environment = ProcessInfo.processInfo.environment
        let output = try URL(fileURLWithPath: #require(environment["CONCEPTSTUDIO_PREVIEW_OUTPUT"]))
        let movies = try URL(fileURLWithPath: #require(environment["CONCEPTSTUDIO_PREVIEW_MOVIES"]))
        let (defaults, suite) = try temporaryPreferences()
        let folder = temporaryTestDirectory()
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        var adapter = try await DemoProject.create(at: folder.appendingPathComponent("NORA7"))
        for image in adapter.images.prefix(19) {
            let name = image.url.deletingPathExtension().lastPathComponent
            try await adapter.saveCaption(
                id: image.id,
                text: "NORA7, " + (DemoProject.preparedCaptions[name] ?? name),
                final: true
            )
        }
        var project = try ProductionProject.create(
            at: folder.appendingPathComponent("City Lights"),
            name: "City Lights"
        )
        try project.saveDefaults(shape: .landscape, style: .photorealistic)
        let session = StudioSession(
            preferences: defaults,
            secrets: MemorySecretStore(),
            adapterLibrary: makeLocalAdapterLibrary(in: folder),
            computeURL: folder.appendingPathComponent("compute.json")
        )
        NSApplication.shared.setActivationPolicy(.accessory)
        NSApplication.shared.appearance = NSAppearance(named: .aqua)
        let (bus, id) = try addBus(to: &project)
        try await busScreens(session, project: project, bus: bus, id: id, output: output)
        try snapshot(project, "01 Rehearsal", output)
        try await buildRooftop(in: &project, images: adapter.images, movies: movies, output: output)
        let evaluator = try ShotEvaluator(scene: bus, shotID: bus.shots[0].id, catalog: ContentCatalog.bundled())
        try await ShotFrameRenderer().writeCleanVideo(
            of: evaluator, look: PrevisLook(scene: bus), to: movies.appendingPathComponent("bus.mp4")
        )
        let rehearsal = try await Self.previewTake(
            in: project, scene: bus, shot: bus.shots[0], image: movies.appendingPathComponent("bus.png"), number: 1
        )
        try await project.commitChoice(project.prepareChoice(
            sceneID: bus.id, shotID: bus.shots[0].id, takeID: rehearsal.id
        ))
        let sample = output.appendingPathComponent("City Lights")
        try FileManager.default.copyItem(at: project.directory, to: sample)
        try await renderCompute()
        var captures: [[String: String]] = []
        let launcher = makeTestSession(preferences: defaults)
        try await captureWindow(
            output, "welcome", WelcomeView(session: launcher, practiceFilm: URL(fileURLWithPath: "/City Lights.zip")),
            width: 1100, height: 720
        )
        // Open this exact fixture with the staged executable before capturing its native views.
        let app = Process()
        app.executableURL = try URL(fileURLWithPath: #require(environment["CONCEPTSTUDIO_MANUAL_EXECUTABLE"]))
        app.arguments = ["production", "inspect", sample.path]
        app.standardOutput = FileHandle.nullDevice
        try app.run()
        app.waitUntilExit()
        try #require(app.terminationStatus == 0)
        let direction = try ProductionProject.open(at: output.appendingPathComponent("02 Direction/City Lights"))
        try await rooftopScreens(session: session, direction: direction, project: project, output: output)
        try await featureScreens(sample: sample, output: output, folder: folder)
        try Self.linkPreviewAdapters(in: &project, adapter: adapter, library: session.adapterLibrary)
        try await captureProductionTraining(
            session: session,
            adapter: adapter,
            output: output,
            filter: [],
            captures: &captures
        )
        try await trainingScreens(output, folder: folder)
    }

    func snapshot(_ project: ProductionProject, _ stage: String, _ output: URL) throws {
        let destination = output.appendingPathComponent(stage)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: project.directory, to: destination.appendingPathComponent("City Lights"))
    }

    private func busScreens(
        _ session: StudioSession, project: ProductionProject, bus: PrevisScene, id: String, output: URL
    ) async throws {
        session.production = project
        session.workspace = .production(project.id)
        session.openScene(bus.id, shotID: bus.shots[0].id)
        session.showShotStep(.setup)
        try await captureWindow(output, "ltx", StudioRootView(session: session), width: 1420, height: 1080)
        try await captureWindow(
            output,
            "accounts",
            FilmSetupView(
                session: session,
                operation: .take(publish: false, long: false),
                route: ServerlessRenderRoute(model: bus.shots[0].model, plan: ShotPlan())
            ),
            width: 740,
            height: 675
        )
        session.editingBlockout = true
        session.sceneShots?.selection = .entities([id])
        session.sceneShots?.playhead = 82
        try await captureWindow(output, "blockout", StudioRootView(session: session), width: 1480, height: 1040)
    }

    private func rooftopScreens(
        session: StudioSession, direction: ProductionProject, project: ProductionProject, output: URL
    ) async throws {
        let scene = try #require(project.scenes.first { $0.name == "Rooftop scene" })
        let shot = scene.shots[1]
        session.editingBlockout = false
        session.production = direction
        try session.worldLibrary.start(project.world)
        session.workspace = .production(project.id)
        session.castSelection = project.assets.first?.id
        try await captureWindow(output, "production", StudioRootView(session: session))
        session.openScene(scene.id, shotID: shot.id)
        session.showShotStep(.setup)
        try await captureWindow(output, "setup", StudioRootView(session: session))
        session.showShotStep(.cast)
        try await captureWindow(output, "shot-cast", StudioRootView(session: session))
        session.showShotStep(.staging)
        try await captureWindow(output, "staging", StudioRootView(session: session))
        session.selectCast()
        try await captureWindow(output, "cast", StudioRootView(session: session))
        session.production = project
        session.openScene(scene.id, shotID: shot.id)
        session.showShotStep(.takes)
        try await captureWindow(output, "takes", StudioRootView(session: session))
        let takes = try project.takes(sceneID: scene.id, shotID: shot.id)
        let selected = try #require(takes.last)
        try await captureWindow(
            output,
            "comparison",
            TakeReview(
                session: session,
                project: project,
                scene: scene,
                shot: shot,
                takes: takes,
                selectedTakeID: selected.id,
                onClose: {},
                onChoose: { _ in }
            )
        )
        session.openScene(scene.id, shotID: scene.shots[2].id, edit: true)
        try await captureWindow(output, "edit", StudioRootView(session: session))
    }

    private func trainingScreens(_ output: URL, folder: URL) async throws {
        let (p, s) = try temporaryPreferences()
        defer { p.removePersistentDomain(forName: s) }
        let demo = makeTestSession(
            preferences: p,
            demoDirectory: folder.appendingPathComponent("Gallery"),
            computeURL: folder.appendingPathComponent("demo-compute.json")
        )
        demo.demoMode = true
        demo.gpu = makeIsolatedWorkspace(demoMode: true, preferences: p)
        demo.useDemo()
        await demo.task?.value
        await demo.analysisTask?.value
        try await Task.sleep(for: .milliseconds(400))
        let gallery = try #require(demo.project)
        await prewarmThumbnails(gallery.images.map(\.url))
        demo.step = .images
        try await captureWindow(output, "images", StudioRootView(session: demo))
        let studio = try #require(gallery.images.first { $0.id == "studio.jpg" })
        try await captureWindow(output, "crop", MediaEditorView(session: demo, media: studio), width: 740, height: 740)
        demo.step = .captioning
        try await captureWindow(output, "captions", StudioRootView(session: demo))
    }

    private func addBus(to project: inout ProductionProject) throws -> (PrevisScene, String) {
        var bus = try project.createScene(named: "Night market")
        bus.shots[0].name = "The wait"
        bus.lighting = .night
        let id = "ent_000000000002"
        bus.entities = [
            PrevisEntity(
                id: id,
                assetID: "person.woman",
                name: "Nora",
                placement: Placement(position: Vec3(0, 0, 0), heading: .pi, scale: 1)
            ),
            PrevisEntity(
                id: "ent_000000000003",
                assetID: "prop.busShelter",
                name: "Bus shelter",
                placement: Placement(position: Vec3(0.2, 0, -1.1), heading: 0, scale: 1)
            ),
            PrevisEntity(
                id: "ent_000000000005",
                assetID: "prop.bench",
                name: "Bench",
                placement: Placement(position: Vec3(2.4, 0, -0.6), heading: 0, scale: 1)
            ),
            PrevisEntity(
                id: "ent_000000000004",
                assetID: "vehicle.bus",
                name: "Night bus",
                placement: Placement(position: Vec3(-9.5, 0, 2.2), heading: .pi / 2, scale: 1)
            ),
        ]
        bus.blocking[0].tracks = [Track(
            entityID: id,
            marks: [ActorMark(
                id: "mark_000000000001",
                time: 0,
                hold: 2.5,
                easeIn: 0,
                easeOut: 0,
                position: Vec3(0, 0, 0),
                gait: .stand
            ), ActorMark(
                id: "mark_000000000002", time: 82.0 / 24, hold: 0, easeIn: 0, easeOut: 0,
                position: Vec3(0.65, 0, 0), gait: .walk
            )]
        )]
        let road = [-9.5, 9.5].enumerated().map { index, x in
            ActorMark(
                id: "mark_00000000000" + String(index + 3), time: Double(index) * 2.5,
                hold: 0, easeIn: 0, easeOut: 0, position: Vec3(x, 0, 2.2), gait: .stand,
                arriveHeading: .pi / 2
            )
        }
        bus.blocking[0].tracks.append(Track(entityID: "ent_000000000004", marks: road))
        bus.shots[0].camera.marks[0].focalLength = 24
        bus.shots[0].canvas = ShotCanvas(width: 1024, height: 576)
        bus.shots[0].frameCount = ShotPlan.frameCount(seconds: 5, model: bus.shots[0].model)
        bus.shots[0].prompt = ShotPrompt(text: """
        A passenger stands under a glass bus shelter at night. The camera stays across the road. \
        Headlights sweep from left to right across the passenger’s face. The passenger watches them disappear, \
        then looks down at the timetable. Rain taps the glass. We hear tyres on wet asphalt.
        """, sceneRevision: bus.revision, writtenBy: "manual")
        try ShotsDocumentFile.save(
            .init(version: ShotsDocument.currentVersion, scenes: [bus]),
            to: project.shotsURL(for: bus.id)
        )
        try project.reloadScenes()
        var busPlan = ShotPlan()
        busPlan.requestedSeconds = 5
        busPlan.namedAspect = .landscape
        busPlan.controls[ShotPlan.megapixels.fieldID] = .double(0.60)
        busPlan.setSource(.none, for: .first)
        busPlan.setSource(.none, for: .last)
        try project.savePlan(busPlan, sceneID: bus.id, shotID: bus.shots[0].id)

        try project.addToScene(shotID: bus.shots[0].id, sceneID: bus.id)
        return (bus, id)
    }

    func captureWindow(
        _ output: URL,
        _ name: String,
        _ content: some View,
        width: CGFloat = 1240,
        height: CGFloat = 820
    ) async throws {
        let view = content.disclosureGroupStyle(StudioDisclosureStyle()).environment(\.colorScheme, .light).environment(
            \.controlActiveState,
            .key
        ).environment(\.locale, Locale(identifier: "en_US")).frame(width: width, height: height)
            .background(Color(nsColor: .windowBackgroundColor))
        let host = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        window.center()
        window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .seconds(1.8))
        let file = output.appendingPathComponent(name + ".png")
        let capture = Process()
        capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        capture.arguments = ["-x", "-o", "-l", String(window.windowNumber), file.path]
        try capture.run(); capture.waitUntilExit()
        try #require(capture.terminationStatus == 0)
    }

    private func addCast(to project: inout ProductionProject, images: [ProjectImage], movies: URL) throws {
        let entries: [(String, ReferenceAssetRole, [String])] = [
            ("NORA7", .character, ["studio", "smiling", "rooftop", "window"]),
            ("Leather jacket", .outfit, ["rooftop"]), ("Burgundy turtleneck", .outfit, ["window"]),
            ("Rooftop", .location, ["skyline"]),
        ]
        for (name, role, pictures) in entries {
            var asset = project.newAsset(name: name, role: role)
            asset.description = name
            try project.storeAsset(asset)
            let urls = try pictures.map { key in
                if key == "skyline" { return movies.appendingPathComponent("skyline.frame-0.png") }
                return try #require(images.first { $0.url.deletingPathExtension().lastPathComponent == key }?.url)
            }
            try project.addPictures(urls, cuts: [:], to: asset.id)
        }
    }

    private func buildRooftop(
        in project: inout ProductionProject,
        images: [ProjectImage],
        movies: URL, output: URL
    ) async throws {
        try addCast(to: &project, images: images, movies: movies)
        let person = project.assets[0].slug, jacket = project.assets[1].slug
        let boards: [(name: String, prompt: String, clips: [String])] = [
            ("Skyline", "The sun catches the distant city skyline.", ["skyline"]),
            (
                "Arrival",
                "NORA7 wears a black leather jacket on the rooftop. She pauses by the railing "
                    + "and looks back at the camera. The low sun catches the city skyline.",
                ["rooftop", "close", "third"]
            ),
            ("Railing", "Two parallel steel rails catch a glint of sun above the city.", ["railing"]),
        ]
        var scene = try project.createScene(named: "Rooftop scene")
        try project.moveScene(scene.id, before: project.storyboard.first)
        let template = scene.shots[0]
        scene.shots = boards.map { board in
            var shot = template
            shot.id = UUID().uuidString
            shot.name = board.name
            shot.frameCount = 124
            shot.canvas = ShotCanvas(width: 1024, height: 576)
            shot.referenceAssetSlugs = board.name == "Arrival" ? [person, jacket, project.assets[3].slug] : []
            shot.prompt = ShotPrompt(text: board.prompt, sceneRevision: scene.revision, writtenBy: "template")
            return shot
        }
        try ShotsDocumentFile.save(
            .init(version: ShotsDocument.currentVersion, scenes: [scene]),
            to: project.shotsURL(for: scene.id)
        )
        try project.reloadScenes()
        for shot in scene.shots {
            try project.addToScene(shotID: shot.id, sceneID: scene.id)
            var plan = try project.plan(sceneID: scene.id, shot: shot)
            plan.namedAspect = .landscape
            plan.controls[ShotPlan.megapixels.fieldID] = .double(0.60)
            plan.setSource(.none, for: .first)
            plan.setSource(.none, for: .last)
            if shot.name == "Arrival" {
                plan.assignOutfit(jacket, to: person, assets: project.assets)
                let picture = try project.importFramePicture(movies.appendingPathComponent("rooftop.frame-0.png"))
                plan.setSource(picture, for: .first)
            }
            try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
        }
        try snapshot(project, "02 Direction", output)
        for (shot, board) in zip(scene.shots, boards) {
            for (index, source) in board.clips.enumerated() {
                var take = try await Self.previewTake(
                    in: project,
                    scene: scene,
                    shot: shot,
                    image: movies.appendingPathComponent(source + ".png"),
                    number: index + 1
                )
                if index == 0 {
                    if shot.name == "Arrival" {
                        take.cost.gpuCost = Self.arrivalExampleCost
                        take.cost.basis = "Simulated cost for the City Lights exercise."
                        try project.saveTake(take, sceneID: scene.id)
                    }
                    try await project.commitChoice(project.prepareChoice(
                        sceneID: scene.id,
                        shotID: shot.id,
                        takeID: take.id
                    ))
                }
            }
        }
    }
}
