import ConceptCore
@testable import ConceptStudio
import Foundation
import ShotsMedia
import Testing

@Suite("Fitting training from a project")
@MainActor struct FittingTrainingTests {
    private func example(in project: StudioProject) -> FittingExample {
        let actor = ProductionAsset(
            assetID: UUID(), slug: "dancer", name: "Dancer", role: .character,
            description: "Keep the same proportions."
        )
        let coat = ProductionAsset(
            assetID: UUID(), slug: "coat", name: "Coat", role: .outfit, description: "Use the pictured weave."
        )
        return FittingExample(
            person: .init(url: project.images[0].url, asset: actor),
            reference: .init(url: project.images[1].url, asset: coat),
            target: project.images[2].url, detail: "Standing beside a window."
        )
    }

    @Test func trainingStagesReviewedBytesAndUsesTheReferenceRecipeWithOrWithoutHub() async throws {
        let project = try await makeDemoProject()
        defer { try? FileManager.default.removeItem(at: project.directory) }
        let example = example(in: project)
        let set = try FittingDataset.save([example], in: project.directory, triggers: ["NORA7"])
        let review = try #require(set.rows.first)
        #expect(review.caption.contains("Keep the same proportions."))
        #expect(review.caption.contains("Use the pictured weave."))
        #expect(review.caption.contains("NORA7 <Subject 1> wears the outfit in <Picture 2>."))
        #expect(review.caption.contains("Standing beside a window."))
        for hasToken in [true, false] {
            let (preferences, suite) = try temporaryPreferences()
            defer { preferences.removePersistentDomain(forName: suite) }
            let agent = H3TestAgent()
            let workspace = H3TrainingTests.connected(preferences, folder: project.directory, agent: agent)
            workspace.chooseTrainingModel(GPUWorkspace.h3BaseModel)
            workspace.triggerWords = "NORA7"
            workspace.hubToken = hasToken ? "synthetic" : ""
            workspace.batchSize = 2
            workspace.samplesEnabled = true
            try workspace.chooseFitting(set)
            #expect(workspace.usesLocalDataset && !workspace.trainingDatasetContainsVideo)
            await workspace.train(datasetRepo: "synthetic/other", captureLocal: {
                throw StudioError.message("Ordinary media must not be captured.")
            })
            let uploads = await agent.uploads
            let originals = try [review.person, review.reference, review.target].map { try Data(contentsOf: $0) }
            #expect(uploads.count == 5)
            #expect(uploads.first { $0.name == "references~1-character~0001.jpg" }?.data == originals[0])
            #expect(uploads.first { $0.name == "references~2-outfit~0001.jpg" }?.data == originals[1])
            #expect(uploads.first { $0.name == "answers~0001.jpg" }?.data == originals[2])
            #expect(uploads.first { $0.name == "answers~0001.txt" }?.data == Data(review.caption.utf8))
            #expect(uploads.contains { $0.name == "pairs.json" })
            let starts = await agent.starts
            let pull = try #require(starts.first { $0.service == "pull-dataset" })
            #expect(pull.params["repo_id"] == nil && pull.params["hf_token"] == nil)
            let params = try #require(starts.first { $0.service == "trainer-aitoolkit" }?.params)
            #expect(params["batch_size"] == .int(1))
            #expect(params["train_audio"] == .bool(false))
            let prompts = SampleGridPlan.prompts(triggers: ["NORA7"]).map(JSONValue.string)
            #expect(params["sample_prompts"] == .array(prompts))
            #expect(params["sample_every"] == params["save_every"])
            #expect(params["augmentation"] == nil && params["regularization"] == nil)
            let model = try #require(params["extra"]?.objectValue?["model"]?.objectValue)
            #expect(model["arch"] == .string("minimax_h3_ref2va"))
            #expect(model["model_kwargs"]?.objectValue?["partition"] == .string("ref2va_pruned"))
            #expect(model["use_training_adapter"] == .bool(false))
            let saved = ProjectTrainingRecord.load(from: project.directory)
            let run = try #require(saved.runs.last)
            #expect(run.isFitting && run.itemCount == 1)
            #expect(saved.fittingDigest == set.digest && run.localInputDigest == set.digest)
            #expect(run.datasetRepo.isEmpty)
        }
    }

    @Test func itemPairsReopenAndReachTheReferenceTrainerInReviewedOrder() async throws {
        let project = try await makeDemoProject()
        defer { try? FileManager.default.removeItem(at: project.directory) }
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        var first = example(in: project)
        first.reference?.asset = ProductionAsset(
            assetID: UUID(), slug: "ball", name: "Ball", role: .item, description: "Keep the blue stripes."
        )
        first.detail = "<Subject 1> catches <Subject 2>."
        var second = first
        second.target = try #require(project.images.dropFirst(3).first?.url)
        second.detail = "<Subject 1> throws <Subject 2>."
        let saved = try FittingDataset.save([first, second], in: project.directory, triggers: ["NORA7"], role: .item)
        let set = try FittingDataset.load(in: project.directory, digest: saved.digest)
        #expect(set.rows.map(\.role) == [.item, .item])
        let agent = H3TestAgent()
        let workspace = H3TrainingTests.connected(preferences, folder: project.directory, agent: agent)
        workspace.chooseTrainingModel(GPUWorkspace.h3BaseModel)
        workspace.triggerWords = "NORA7"
        try workspace.chooseFitting(set)
        await workspace.train(datasetRepo: "", captureLocal: { throw StudioError.message("Expected pairs.") })
        let uploads = await agent.uploads
        let data = try #require(uploads.first { $0.name == "pairs.json" }?.data)
        let manifest = try JSONDecoder().decode([String: JSONValue].self, from: data)
        #expect(manifest["roles"] == .array([.string("character"), .string("item")]))
        for (index, row) in set.rows.enumerated() {
            let number = "000\(index + 1)"
            #expect(row.caption.contains("NORA7. " + [first.detail, second.detail][index]))
            #expect(row.caption.contains("Keep the blue stripes."))
            #expect(!row.caption.contains("wears"))
            #expect(uploads.contains { $0.name == "references~1-character~\(number).jpg" })
            #expect(uploads.contains { $0.name == "references~2-item~\(number).jpg" })
            #expect(uploads.first { $0.name == "answers~\(number).txt" }?.data == Data(row.caption.utf8))
        }
        let starts = await agent.starts
        let params = try #require(starts.first { $0.service == "trainer-aitoolkit" }?.params)
        let model = try #require(params["extra"]?.objectValue?["model"]?.objectValue)
        #expect(model["model_kwargs"]?.objectValue?["partition"] == .string("ref2va_pruned"))
        let row = try #require(set.rows.first)
        try Data(contentsOf: row.person).write(to: row.reference, options: .atomic)
        #expect(throws: StudioError.self) { try FittingDataset.load(in: project.directory, digest: saved.digest) }
    }

    @Test func propRequiresTwoDistinctRolesAnExplicitActionAndAnUnseenAnswer() async throws {
        let project = try await makeDemoProject()
        defer { try? FileManager.default.removeItem(at: project.directory) }
        var pair = example(in: project)
        pair.reference = pair.person
        pair.detail = "<Subject 1> lifts <Subject 2>."
        #expect(throws: StudioError.self) { try pair.example(triggers: ["NORA7"], role: .item) }
        pair.reference = .init(url: project.images[1].url)
        pair.target = pair.reference?.url
        #expect(throws: StudioError.self) {
            try FittingDataset.save([pair], in: project.directory, triggers: ["NORA7"], role: .item)
        }
        pair.target = project.images[2].url
        for line in ["", "<Subject 1> lifts a ball.", "<Subject 1> lifts <Subject 3>."] {
            pair.detail = line
            #expect(throws: StudioError.self) { try pair.example(triggers: ["NORA7"], role: .item) }
        }
    }

    @Test func repeatAndCastWarningsFollowTheSavedLocalCheckpoint() async throws {
        let project = try await makeDemoProject()
        let movie = temporaryTestDirectory()
        defer {
            try? FileManager.default.removeItem(at: project.directory)
            try? FileManager.default.removeItem(at: movie)
        }
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let agent = H3TestAgent()
        let workspace = H3TrainingTests.connected(preferences, folder: project.directory, agent: agent)
        workspace.chooseTrainingModel(GPUWorkspace.h3BaseModel)
        workspace.triggerWords = "NORA7"
        let set = try FittingDataset.save([example(in: project)], in: project.directory, triggers: ["NORA7"])
        try workspace.chooseFitting(set)
        workspace.baseModel = "other/model"
        await workspace.train(datasetRepo: "synthetic/other")
        #expect(await agent.uploads.isEmpty)
        #expect(await agent.starts.isEmpty)
        workspace.baseModel = GPUWorkspace.h3BaseModel
        workspace.triggerWords = "CHANGED"
        await workspace.train(datasetRepo: "synthetic/other")
        #expect(await agent.uploads.isEmpty)
        workspace.triggerWords = "NORA7"
        await workspace.train(datasetRepo: "")
        let run = try #require(workspace.runHistory.last)
        var production = try ProductionProject.create(at: movie)
        var actor = production.newAsset(name: "Dancer", role: .character)
        actor.adapterID = UUID()
        try production.storeAsset(actor)
        let route = ShotRoute(slug: actor.slug, method: .adapter, runID: run.runID, checkpoint: "fit.safetensors")
        let resolve: (UUID) throws -> URL = { _ in project.directory }
        #expect(production.adapterVariantWarning(for: route, takeVariant: .ref2va, adapterFolder: resolve) == nil)
        #expect(production.adapterVariantWarning(for: route, takeVariant: .fl2va, adapterFolder: resolve)?
            .contains("Ref2VA") == true)
        let reopened = H3TrainingTests.connected(preferences, folder: project.directory, agent: H3TestAgent())
        #expect(reopened.fittingDigest == set.digest)
        reopened.fittingDigest = nil
        reopened.result?.state = .saved(folder: project.directory.path)
        reopened.repeatSettings(from: run)
        #expect(reopened.fittingDigest == set.digest && reopened.isH3Training)
    }

    @Test func aRemovedTrailingTriggerCannotMatchTheEarlierCaptionOnReopen() async throws {
        let project = try await makeDemoProject()
        defer { try? FileManager.default.removeItem(at: project.directory) }
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let set = try FittingDataset.save([example(in: project)], in: project.directory, triggers: ["NORA7", "SUIT8"])
        let row = try #require(set.rows.first)
        #expect(row.matches(["NORA7", "SUIT8"]) && !row.matches(["NORA7"]))
        let original = H3TrainingTests.connected(preferences, folder: project.directory, agent: H3TestAgent())
        original.chooseTrainingModel(GPUWorkspace.h3BaseModel)
        try original.chooseFitting(set)
        let agent = H3TestAgent()
        let reopened = H3TrainingTests.connected(preferences, folder: project.directory, agent: agent)
        reopened.chooseTrainingModel(GPUWorkspace.h3BaseModel)
        #expect(reopened.fittingTrainingIssue == nil && !reopened.usesRegularization)
        reopened.triggerWords = "NORA7"
        await reopened.train(datasetRepo: "")
        #expect(await agent.uploads.isEmpty)
        #expect(await agent.starts.isEmpty)
        #expect(reopened.message.contains("triggers changed"))
    }

    @Test func wrongRoleLeakedAnswerAndRepeatedAnswersAreRefused() async throws {
        let project = try await makeDemoProject()
        defer { try? FileManager.default.removeItem(at: project.directory) }
        let original = example(in: project)
        var wrong = original
        wrong.reference = original.person
        #expect(throws: StudioError.self) { try wrong.example(triggers: ["NORA7"]) }
        wrong = original
        wrong.target = original.reference?.url
        #expect(throws: StudioError.self) {
            try FittingDataset.save([wrong], in: project.directory, triggers: ["NORA7"])
        }
        #expect(throws: StudioError.self) {
            try FittingDataset.save([original, original], in: project.directory, triggers: ["NORA7"])
        }
        wrong = original
        wrong.person = nil
        #expect(throws: StudioError.self) { try wrong.example(triggers: ["NORA7"]) }
    }

    @Test func resumeUsesOriginalReferencesAndRefusesChangesBeforeUpload() async throws {
        let project = try await makeDemoProject()
        defer { try? FileManager.default.removeItem(at: project.directory) }
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let agent = H3TestAgent()
        let workspace = H3TrainingTests.connected(preferences, folder: project.directory, agent: agent)
        workspace.chooseTrainingModel(GPUWorkspace.h3BaseModel)
        workspace.triggerWords = "NORA7"
        let set = try FittingDataset.save([example(in: project)], in: project.directory, triggers: ["NORA7"])
        try workspace.chooseFitting(set)
        await workspace.train(datasetRepo: "")
        var run = try #require(workspace.runHistory.last)
        run.result?.state = .saved(folder: project.directory.path)
        run.points = [.init(step: 200, loss: 0.1)]
        workspace.result = run.result
        workspace.fittingDigest = nil
        await workspace.resumeRun(run, totalSteps: 400)
        #expect(await agent.uploads.count == 10)
        let resumed = await agent.starts.last { $0.service == "trainer-aitoolkit" }
        #expect(resumed?.params["resume"] == .bool(true))
        let starts = await agent.starts.count
        let row = try #require(set.rows.first)
        try FileManager.default.removeItem(at: row.reference)
        workspace.result?.state = .saved(folder: project.directory.path)
        await workspace.resumeRun(run, totalSteps: 600)
        #expect(await agent.starts.count == starts)
        #expect(await agent.uploads.count == 10)
    }
}
