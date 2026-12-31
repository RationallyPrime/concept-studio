import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import Testing

@MainActor
struct TrainedModelUseTests {
    private func run(
        _ id: String, model: String, state: TrainingResult.State, day: Double = 0, folder: URL? = nil
    ) throws -> TrainingRun {
        let row = try #require(ModelTable.shared.models.first { $0.id == model })
        return TrainingRun(
            runID: id, trainer: row.trainer, datasetRepo: "fixture", datasetContainsVideo: false,
            paramsJSON: JSONValue.object(["base_model": .string(row.modelRef)]).pythonDumpsData(),
            volumeID: "fixture", startedAt: Date(timeIntervalSince1970: day * 86400), updatedAt: Date(),
            result: TrainingResult(
                runID: id, outputRepo: "artist/nora", destination: .hub, volumeID: "fixture", state: state
            ),
            localFolder: folder?.path, podSpendAtStart: 0
        )
    }

    @Test func onlyAFinishedModelThatStudioRendersWithCanGoIntoAFilm() throws {
        let id = UUID()
        func place(_ model: String, _ state: TrainingResult.State, folder: URL? = nil) throws -> TrainedModel.Place? {
            let run = try run("run", model: model, state: state, folder: folder)
            return TrainedModel(run: run, state: state, adapter: id)?.place
        }
        #expect(try place("minimax-h3", .pushed(repo: "artist/nora")) == .hub("artist/nora"))
        #expect(try place("ltx-2.5", .pushed(repo: "artist/nora")) == .hub("artist/nora"))
        // A copy on this Mac needs no download.
        let folder = URL(fileURLWithPath: "/results/run")
        #expect(try place("minimax-h3", .pushed(repo: "artist/nora"), folder: folder) == .mac)
        #expect(try place("minimax-h3", .saved(folder: folder.path)) == .mac)
        for state in [TrainingResult.State.training, .pending, .failed] {
            #expect(try place("minimax-h3", state) == nil)
        }
        #expect(try place("minimax-h3-image", .pushed(repo: "artist/nora")) == .hub("artist/nora"))
        let other = try #require(ModelTable.shared.models.first { AdapterModel(rawValue: $0.id) == nil })
        #expect(try place(other.id, .pushed(repo: "artist/nora")) == nil)
    }

    /// The person would link the adapter and only then learn that the live picture worker can't load it.
    @Test(arguments: [false, true])
    func anH3ImageRunIsOfferedToAFilmOnlyWhenPicturesCanUseIt(ready: Bool) async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = makeTestSession()
        session.production = try ProductionProject.create(at: root, name: "City Lights")
        session.adapterID = UUID()
        func controls(_ model: String) throws -> ShotControls {
            session.gpu.runHistory = try [run(model, model: model, state: .pushed(repo: "artist/nora"))]
            return ShotControls(content: UseTrainedModelButton(session: session)
                .environment(\.stillWorkerLoadsAdapters, ready))
        }
        let offer = "Use in City Lights…"
        let image = try controls("minimax-h3-image")
        defer { image.close() }
        try await image.requireText(ready ? offer : "Studio’s pictures can’t use H3 Image adapters yet.")
        #expect(image.containsText(offer) == ready)
        let video = try controls("minimax-h3")
        defer { video.close() }
        try await video.requireText(offer)
    }

    @Test func aShotFindsPublishedRunsAndTheNewestSavedCheckpoint() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        func save(_ id: String, _ names: [String]) throws -> URL {
            let folder = root.appendingPathComponent("results/\(id)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for name in names {
                try Data("weights".utf8).write(to: folder.appendingPathComponent(name))
            }
            return folder
        }
        let old = try save("old", ["nora.safetensors"])
        let new = try save("new", ["nora_000000500.safetensors", "nora_000001000.safetensors"])
        var record = ProjectTrainingRecord()
        record.runs = try [
            run("new", model: "minimax-h3", state: .saved(folder: new.path), day: 2, folder: new),
            run("old", model: "minimax-h3", state: .saved(folder: old.path), day: 1, folder: old),
            run("first", model: "minimax-h3", state: .pushed(repo: "artist/nora"), day: 3),
            run("second", model: "minimax-h3", state: .pushed(repo: "artist/nora"), day: 4),
            run("other", model: "ltx-2.5", state: .pushed(repo: "artist/nora-ltx"), day: 5),
        ]
        try record.save(to: root)

        // Two runs in one repository are one download.
        let published = TrainedModel.published(in: root, adapter: UUID(), model: .h3)
        #expect(published.map(\.runID) == ["second"])
        let newest = try #require(
            ShotPlan.newestCheckpoint(in: root, choices: ShotPlan.checkpoints(in: root))
        )
        #expect(newest.run == "new" && newest.path == "nora_000001000.safetensors")
    }

    @Test func theImportSuggestsTheFinalAdapter() throws {
        func newest(_ paths: [String]) throws -> String? {
            try HubArtifactImport.Catalog(
                location: HubArtifactLocation("artist/nora"), commit: "a",
                files: paths.map { HubFile(path: $0, size: 1, oid: "", isLFS: false) }
            ).newestAdapter
        }
        let steps = ["nora_000000900.safetensors", "nora_000001000.safetensors", "README.md"]
        #expect(try newest(steps) == "nora_000001000.safetensors")
        #expect(try newest(steps + ["nora.safetensors"]) == "nora.safetensors")
        #expect(try newest(["README.md"]) == nil)
    }

    @Test func linkingAddsTheModelToACharacterAndKeepsItsPictures() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let adapter = UUID()
        let made = try project.link(adapter, to: nil, named: " Nora ")
        #expect(made.name == "Nora" && made.role == .character)
        var other = project.newAsset(name: "Ravi", role: .character)
        other.description = "A tall man in a grey coat."
        try project.storeAsset(other)
        _ = try project.link(adapter, to: other.id, named: "")
        let saved = try ProductionProject.open(at: root).assets
        #expect(saved.map(\.adapterID) == [adapter, adapter])
        #expect(saved.first { $0.id == other.id }?.description == other.description)
        #expect(project.defaultRoute(for: other.slug).method == .adapter)
    }
}
