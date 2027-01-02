import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import Testing

@MainActor
@Suite("Production folder and sidebar journeys")
struct ProductionRoutingTests {
    let preferences = IsolatedDefaults()
    let parent = temporaryTestDirectory("production-routing")

    private func clean() {
        preferences.remove()
        try? FileManager.default.removeItem(at: parent)
    }

    @Test func practiceFilmOpensAsACopyAndLeavesOtherFoldersAlone() async throws {
        defer { clean() }
        let original = parent.appendingPathComponent("City Lights")
        _ = try ProductionProject.create(at: original, name: "City Lights")
        let archive = parent.appendingPathComponent("City Lights.zip")
        let pack = try Process.run(
            URL(fileURLWithPath: "/usr/bin/ditto"),
            arguments: ["-c", "-k", "--keepParent", original.path, archive.path]
        )
        pack.waitUntilExit()
        let session = makeTestSession(preferences: preferences.defaults)
        let copy = parent.appendingPathComponent("My films")
        session.openPracticeFilm(from: archive, at: copy)
        await session.task?.value
        #expect(session.production?.directory.standardizedFileURL == copy.standardizedFileURL)
        #expect(await session.releaseProject())

        let taken = parent.appendingPathComponent("Holiday")
        try FileManager.default.createDirectory(at: taken, withIntermediateDirectories: true)
        try Data("notes".utf8).write(to: taken.appendingPathComponent("notes.txt"))
        session.openPracticeFilm(from: archive, at: taken)
        await session.task?.value
        #expect(session.production == nil)
        #expect(session.errorMessage?.contains("already has other files") == true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: taken.path) == ["notes.txt"])
    }

    @Test func twoScenesShareCastWhileBlockingAndShotSelectionReopenIndependently() async throws {
        defer { clean() }
        let session = makeTestSession(preferences: preferences.defaults)
        let directory = parent.appendingPathComponent("City Lights")
        session.createProduction(at: directory)
        await session.task?.value
        var project = try #require(session.production)
        #expect(session.workspace == .production(project.id))
        #expect(session.project == nil)
        let member = project.newAsset(name: "Nora", role: .character)
        try project.storeAsset(member)
        session.production = project

        var scenes: [PrevisScene] = []
        for (index, name) in ["Rooftop", "Market"].enumerated() {
            session.startScene(named: name, in: directory, creatingProduction: false)
            await session.task?.value
            let store = try #require(session.shots)
            let id = try #require(store.currentSceneID)
            #expect(session.workspace == .sceneShots(project.id, id))
            #expect(store.plateFolder?.standardizedFileURL == directory
                .appendingPathComponent("Shots/Plates", isDirectory: true).standardizedFileURL)
            var actor = ShotsSamples.twoPersonWalk().scenes[0].entities[0]
            actor.placement.position = Vec3(Double(index + 1), 0, 0)
            actor.referenceAssetSlug = member.slug
            try store.perform(.addEntity(id, actor))
            let shot = try #require(store.currentShotID)
            try store.perform(.renameShot(shot, name: "\(name) wide"))
            try scenes.append(#require(store.currentScene))
        }

        session.selectCast()
        #expect(session.workspace == .castWorld(project.id))
        #expect(await session.releaseProject())
        session.openRecent(directory.path)
        await session.task?.value
        let reopened = try #require(session.production)
        #expect(reopened.id == project.id)
        #expect(reopened.assets.map(\.id) == [member.id])
        for expected in scenes {
            let shot = try #require(member.usedShots(in: expected).first)
            session.openScene(expected.id, shotID: shot.id)
            #expect(session.shots?.currentScene == expected)
            #expect(session.shots?.document.scenes.count == 1)
            #expect(session.shots?.currentShot?.name == "\(expected.name) wide")
            session.openScene(expected.id, edit: true)
            #expect(session.workspace == .sceneEdit(reopened.id, expected.id))
            #expect(session.shots?.currentSceneID == expected.id)
        }
        #expect(await session.releaseProject())
    }

    @Test func undoReachesTheLatestChangeInAnotherScene() async throws {
        defer { clean() }
        let session = makeTestSession(preferences: preferences.defaults)
        let directory = parent.appendingPathComponent("City Lights")
        session.startScene(named: "Rooftop", in: directory, creatingProduction: true)
        await session.task?.value
        let rooftop = try #require(session.selectedSceneID)
        let shot = try #require(session.shots?.currentShot)
        try session.shots?.perform(.renameShot(shot.id, name: "City skyline"))

        session.startScene(named: "Market", in: directory, creatingProduction: false)
        await session.task?.value
        let market = try #require(session.selectedSceneID)
        #expect(market != rooftop)
        // The film has one Undo, so it says which scene it changed and offers to go there.
        let undo = try #require(session.undoTarget)
        undo.undo()
        let notice = try #require(session.filmUndo?.notice)
        #expect(notice.text.contains("Rooftop") && session.selectedSceneID == market)
        session.open(notice.place)
        #expect(session.selectedSceneID == rooftop && session.shots?.currentShot?.name == shot.name)

        session.openScene(market)
        undo.redo()
        session.openScene(rooftop)
        #expect(session.shots?.currentShot?.name == "City skyline")
        #expect(await session.releaseProject())
    }

    @Test func reopeningTheCurrentProductionLoadsItsJustEditedBlocking() async throws {
        defer { clean() }
        let session = makeTestSession(preferences: preferences.defaults)
        let directory = parent.appendingPathComponent("Current")
        session.startScene(named: "Morning", in: directory, creatingProduction: true)
        await session.task?.value
        let store = try #require(session.shots)
        let id = try #require(store.currentSceneID)
        let shot = try #require(store.currentShotID)
        try store.perform(.renameShot(shot, name: "Door opens"))
        session.openProject(url: directory)
        await session.task?.value
        let reopened = try #require(session.production)
        #expect(session.workspace == .production(reopened.id))
        #expect(session.selectedSceneID == nil)
        session.openScene(id, shotID: shot)
        #expect(session.shots !== store)
        #expect(session.shots?.currentShot?.name == "Door opens")
        #expect(await session.releaseProject())
    }

    @Test func failedOpenKeepsTheSelectedSceneAndLeavesAmbiguousFolderAlone() async throws {
        defer { clean() }
        let session = makeTestSession(preferences: preferences.defaults)
        let directory = parent.appendingPathComponent("Current")
        session.startScene(named: "Interior", in: directory, creatingProduction: true)
        await session.task?.value
        let store = try #require(session.shots)
        let originalRoute = session.workspace

        let ambiguous = parent.appendingPathComponent("Ambiguous")
        _ = try StudioProject.create(at: ambiguous)
        let job = ambiguous.appendingPathComponent("job.yaml")
        let original = try Data(contentsOf: job)
        let record = ambiguous.appendingPathComponent("production.json")
        let sentinel = Data("preserve me".utf8)
        try sentinel.write(to: record)
        session.openProject(url: ambiguous)
        await session.task?.value
        #expect(session.workspace == originalRoute)
        #expect(session.shots === store)
        #expect(session.errorMessage?.contains("both job.yaml and production.json") == true)
        #expect(try Data(contentsOf: job) == original)
        #expect(try Data(contentsOf: record) == sentinel)
        #expect(await session.releaseProject())
    }

    @Test func decliningNewSceneKeepsTheOfflineDemoAndItsCaptionDraft() async throws {
        defer { clean() }
        let session = makeTestSession(preferences: preferences.defaults)
        session.useDemo()
        await session.task?.value
        let project = try #require(session.project)
        let sample = try #require(project.images.first)
        let draft = CaptionDraft(text: "Nora on the rooftop.", isFinal: false)
        session.setCaptionDraft(draft, for: sample.id)
        session.showShots()
        let scene = try #require(session.shots?.currentScene)
        let target = parent.appendingPathComponent("Untitled Production")

        session.startScene(named: "Rooftop", in: target, creatingProduction: true)
        #expect(await eventually { session.pendingPrompt != nil })
        try session.answer(#require(session.pendingPrompt), .cancel)
        await Task.yield()
        #expect(session.demoMode)
        #expect(session.workspace == .shots)
        #expect(session.shots?.currentScene == scene)
        #expect(session.captionDraft(for: sample) == draft)
        #expect(session.adapterLibrary.entries.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: target.path))
        #expect(await session.releaseProject())
    }

    @Test func comparingCastCheckpointsOpensTheSelectedAdaptersResultsAndKeepsTheProduction() async throws {
        defer { clean() }
        let folder = parent.appendingPathComponent("Nora")
        var adapter = try StudioProject.create(at: folder)
        adapter.job.concepts = try [Concept(trigger: "NORA7")]
        try adapter.save()
        let library = makeLocalAdapterLibrary(in: parent)
        let id = try library.register(folder).id
        let session = StudioSession(
            preferences: preferences.defaults,
            secrets: MemorySecretStore(),
            adapterLibrary: library,
            computeURL: parent.appendingPathComponent("compute.json")
        )
        let project = try ProductionProject.create(at: parent.appendingPathComponent("City Lights"))
        session.production = project
        session.selectCast()
        session.openAdapter(id, comparingCheckpoints: true)
        await session.task?.value
        #expect(session.production?.id == project.id)
        #expect(session.workspace == .adapter(id))
        #expect(session.step == .monitor)
        #expect(session.monitorTab == .results)
        #expect(await session.releaseProject())
    }

    @Test func theSameAdapterResumesFromTwoProductionsWithItsOwnCheckpoint() async throws {
        defer { clean() }
        let session = makeTestSession(preferences: preferences.defaults)
        let dataset = parent.appendingPathComponent("Nora")
        var adapter = try StudioProject.create(at: dataset)
        adapter.job.concepts = try [Concept(trigger: "NORA7")]
        try adapter.save()
        let yaml = dataset.appendingPathComponent("job.yaml")
        let original = try Data(contentsOf: yaml)
        let resultFolder = dataset.appendingPathComponent("results/run-a")
        try FileManager.default.createDirectory(at: resultFolder, withIntermediateDirectories: true)
        let weights = Data("retrieved checkpoint fixture".utf8)
        try weights.write(to: resultFolder.appendingPathComponent("adapter.safetensors"))
        let result = TrainingResult(
            runID: "run-a", outputRepo: "", destination: .download,
            volumeID: "", state: .saved(folder: resultFolder.path)
        )
        try ProjectTrainingRecord(results: [result]).save(to: dataset)

        session.openProject(url: dataset)
        await session.task?.value
        let adapterID = try #require(session.adapterID)
        #expect(session.workspace == .adapter(adapterID))
        session.showTraining(.review)
        for name in ["City Lights", "Harbour"] {
            let directory = parent.appendingPathComponent(name)
            session.createProduction(at: directory)
            await session.task?.value
            let projectID = try #require(session.production?.id)
            session.selectAdapterLibrary()
            session.openAdapter(adapterID)
            await session.task?.value
            #expect(session.production?.id == projectID)
            #expect(session.workspace == .adapter(adapterID))
            #expect(session.step == .review)
            let actual = try #require(session.project?.directory)
            let saved = try #require(ProjectTrainingRecord.load(from: actual).results.first?.savedFolder)
            #expect(try Data(contentsOf: URL(fileURLWithPath: saved).appendingPathComponent("adapter.safetensors"))
                == weights)
            session.selectProduction()
            #expect(session.workspace == .production(projectID))
        }
        #expect(session.adapterLibrary.entries.map(\.id) == [adapterID])
        #expect(try Data(contentsOf: yaml) == original)
        #expect(await session.releaseProject())
    }
}
