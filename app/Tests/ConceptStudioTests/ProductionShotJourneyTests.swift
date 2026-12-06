import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import Testing

@MainActor
extension CockpitComfyClientTests {
    @Test func productionShotRendersIndependentTakesAndReopensTheChosenPrint() async throws {
        let directory = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var project = try ProductionProject.create(at: directory)
        var scene = try project.createScene(named: "Doorway")
        scene.shots[0].prompt = ShotPrompt(
            text: "She opens the door.",
            sceneRevision: scene.revision,
            writtenBy: "template"
        )
        let shot = scene.shots[0]
        try ShotsDocumentFile.save(
            ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene]),
            to: project.shotsURL(for: scene.id)
        )
        var plan = ShotPlan.suggested(for: shot)
        plan.branches = [.manualPrompts]
        plan.takeCount = 2
        plan.fixedSeed = 1041
        plan.controls["35.soundscape"] = .string("Birds through the open door")
        try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
        let batch = try await project.freezeTakes(scene: scene, shot: shot, plan: plan, catalog: .bundled()) { _ in
            throw StudioError.message("This shot has no adapter.")
        }
        #expect(Set(batch.map(\.id)).count == 2)
        let jobs = ComputeJobList()
        jobs.makeBookmark = { Data($0.path.utf8) }
        jobs.resolveBookmark = { try URL(fileURLWithPath: #require(String(data: $0, encoding: .utf8))) }
        try jobs.enqueueTakes(batch, sceneID: scene.id, in: project, budget: 1)
        let movie = directory.appendingPathComponent("stub.mp4")
        try ProductionMovieFixture.copy(frames: shot.frameCount, to: movie)
        let bytes = try Data(contentsOf: movie)
        let endpoint = try #require(URL(string: "https://render.invalid"))
        for take in batch {
            try jobs.dispatch(take.id, podID: nil, external: endpoint, ceiling: 1, spend: 0)
            let wire = renderSession(returning: bytes)
            defer { wire.invalidateAndCancel() }
            let renderer = try TakeRenderer(
                project: project,
                sceneID: scene.id,
                endpoint: endpoint,
                jobs: jobs,
                session: wire
            )
            try await renderer.submit(take, rental: nil, approve: {})
            let posted = try #require(CockpitComfyTestProtocol.script.withLock { $0.requests.first?.httpBody })
            let receipt = try project.take(sceneID: scene.id, shotID: shot.id, id: take.id)
            let body = try Data(contentsOf: directory.appendingPathComponent(#require(receipt.request.submittedPath)))
            #expect(posted == body)
            #expect(try JSONValue(parsing: body).objectValue?["client_id"]?.stringValue == take.id.uuidString)
            #expect(receipt.playableOutput?.media?.frameCount == shot.frameCount)
            if take.id == batch[0].id {
                plan.fixedSeed = 2062
                plan.recipeID = .longTake
                plan.controls["35.soundscape"] = .string("Rain")
                try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
                let choice = try await project.prepareChoice(sceneID: scene.id, shotID: shot.id, takeID: take.id)
                try project.commitChoice(choice)
            }
        }
        #expect(jobs.records.map(\.state) == [.done, .done])
        let reopened = try ProductionProject.open(at: directory)
        let original = try reopened.take(sceneID: scene.id, shotID: shot.id, id: batch[0].id)
        #expect(original.request.recipeID == .clip && original.request.seed == 1041)
        #expect(original.request.controls["35.soundscape"]?.stringValue == "Birds through the open door")
        #expect(try reopened.plan(sceneID: scene.id, shot: shot).fixedSeed == 2062)
        let edit = try reopened.edit(for: scene.id)
        #expect(edit.chosenTakeByShot == [shot.id: batch[0].id.uuidString])
        #expect(try reopened.chosenMovies(for: scene.id, edit: edit)[shot.id]?.path
            .contains(batch[0].id.uuidString) == true)
    }

    private func renderSession(returning movie: Data) -> URLSession {
        let history = """
        {"p":{"status":{"completed":true,"status_str":"success"},
        "outputs":{"71":{"images":[{"filename":"clip.mp4","type":"output","subfolder":"shot"}]}}}}
        """
        return CockpitComfyTestProtocol.session(replies: [
            .init(#"{"prompt_id":"p"}"#), .init(history),
            .init(status: 200, headers: ["Content-Type": "video/mp4"], body: movie),
        ])
    }
}
