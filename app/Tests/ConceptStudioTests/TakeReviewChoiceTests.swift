import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import Testing

@Suite("Production chosen takes")
@MainActor
struct TakeReviewChoiceTests {
    @Test func laterDeliveryPreservesChoiceAndShorterReplacementRequiresExplicitTrimApproval() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Arrival")
        let shot = try #require(scene.shots.first)
        let first = try await ProductionMovieFixture.deliver(in: project, sceneID: scene.id, shotID: shot.id, frames: 9)
        let choice = try await project.prepareChoice(sceneID: scene.id, shotID: shot.id, takeID: first.id)
        try project.commitChoice(choice)
        try project.addToScene(shotID: shot.id, sceneID: scene.id)
        var trimmed = try project.edit(for: scene.id)
        trimmed.placements[0].inFrame = 2
        trimmed.placements[0].outFrameExclusive = 7
        try AtomicFile.write(JSONEncoder().encode(trimmed), to: project.editURL(for: scene.id))

        let later = try await ProductionMovieFixture.deliver(in: project, sceneID: scene.id, shotID: shot.id, frames: 4)
        let reopened = try ProductionProject.open(at: root)
        #expect(try reopened.edit(for: scene.id) == trimmed)
        let preview = try await reopened.prepareChoice(sceneID: scene.id, shotID: shot.id, takeID: later.id)
        #expect(preview.affected == ["Placement 1: frames 2–6 → 2–3."])
        // Dismissing the alert drops the preview; neither publication nor preparation writes scene.json.
        #expect(try ProductionProject.open(at: root).edit(for: scene.id) == trimmed)

        try reopened.addToScene(shotID: shot.id, sceneID: scene.id)
        #expect(throws: FilmConflict.self) { try reopened.commitChoice(preview) }
        let fresh = try await reopened.prepareChoice(sceneID: scene.id, shotID: shot.id, takeID: later.id)
        try reopened.commitChoice(fresh)
        let result = try ProductionProject.open(at: root).edit(for: scene.id)
        #expect(result.chosenTakeByShot[shot.id] == later.id.uuidString)
        #expect(result.placements.count == 2)
        #expect(result.placements[0].inFrame == 2)
        #expect(result.placements[0].outFrameExclusive == 4)
        #expect(result.placements[1].inFrame == nil)
        #expect(result.placements[1].outFrameExclusive == nil)
    }

    /// Placements hold source frames, so a take at another rate needs other numbers for the same moments. The first
    /// use keeps its own trim, the second its own, and an untrimmed third stays whole.
    @Test func aTakeAtAnotherFrameRateKeepsEachPlacementsMoments() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Kitchen")
        let shot = try #require(scene.shots.first)
        var fast = try await ProductionMovieFixture.deliver(in: project, sceneID: scene.id, shotID: shot.id, frames: 4)
        // The same shot at 48 fps, with times rounded to milliseconds as some movie files store them.
        let media = TakeMedia(
            startSeconds: 0, frameCount: 18, frameRateNumerator: 48, frameRateDenominator: 1, durationSeconds: 0.375,
            presentationTimes: (0 ..< 18).map { (Double($0) / 48 * 1000).rounded() / 1000 }, width: 320, height: 576,
            audioTracks: 0
        )
        let movie = fast.outputs[0]
        fast.outputs = [TakeOutput(
            server: movie.server, role: movie.role, relativePath: movie.relativePath, format: movie.format,
            byteCount: movie.byteCount, digest: movie.digest, downloadedAt: movie.downloadedAt, media: media
        )]
        try project.saveTake(fast, sceneID: scene.id)
        var edit = SceneEdit()
        for _ in 0 ..< 3 {
            edit.append(shotID: shot.id)
        }
        edit.placements[0].inFrame = 4
        edit.placements[0].outFrameExclusive = 14
        edit.placements[1].outFrameExclusive = 6
        edit.chosenTakeByShot[shot.id] = fast.id.uuidString
        try AtomicFile.write(JSONEncoder().encode(edit), to: project.editURL(for: scene.id))

        let film = try await ProductionMovieFixture.deliver(in: project, sceneID: scene.id, shotID: shot.id, frames: 9)
        let reopened = try ProductionProject.open(at: root)
        let choice = try await reopened.prepareChoice(sceneID: scene.id, shotID: shot.id, takeID: film.id)
        #expect(choice.affected == ["Placement 1: frames 4–13 → 2–6.", "Placement 2: frames 0–5 → 0–2."])
        try reopened.commitChoice(choice)
        let saved = try ProductionProject.open(at: root).edit(for: scene.id)
        #expect(saved.placements.map(\.inFrame) == [2, nil, nil])
        #expect(saved.placements.map(\.outFrameExclusive) == [7, 3, nil])
        let cut = try await reopened.resolveCut(scene: scene, edit: saved)
        #expect(cut.placements.map(\.range.duration) == [5, 3, 9].map { TakeReviewTiming.shotTime($0) })
    }

    @Test func visitCountsOnlyDeliveredTakesForThisProductionSceneAndShot() async throws {
        let root = temporaryTestDirectory(), suite = UUID().uuidString
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Window")
        let shot = try #require(scene.shots.first)
        let chosen = try await ProductionMovieFixture.deliver(
            in: project,
            sceneID: scene.id,
            shotID: shot.id,
            frames: 4
        )
        let delivered = try await ProductionMovieFixture.deliver(
            in: project,
            sceneID: scene.id,
            shotID: shot.id,
            frames: 9
        )
        var pending = delivered
        pending.execution.state = .collecting
        let batch = [chosen, delivered]
        func newIDs(_ takes: [TakeRecord], in projectID: UUID) -> [UUID] {
            ShotTakeVisits.newTakes(
                in: takes,
                projectID: projectID,
                sceneID: scene.id,
                shotID: shot.id,
                chosen: chosen.id.uuidString,
                defaults: defaults
            ).map(\.id)
        }
        #expect(newIDs([chosen, pending], in: project.id).isEmpty)
        #expect(newIDs(batch, in: project.id) == [delivered.id])
        ShotTakeVisits.record(
            [chosen, pending],
            projectID: project.id,
            sceneID: scene.id,
            shotID: shot.id,
            defaults: defaults
        )
        #expect(newIDs(batch, in: project.id) == [delivered.id])
        ShotTakeVisits.record(batch, projectID: project.id, sceneID: scene.id, shotID: shot.id, defaults: defaults)
        #expect(newIDs(batch, in: project.id).isEmpty)
        #expect(newIDs(batch, in: UUID()) == [delivered.id])
    }

    @Test func partialCollectionCannotBecomeChosenOrStartARepair() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Window")
        let shot = try #require(scene.shots.first)
        var take = try await ProductionMovieFixture.deliver(in: project, sceneID: scene.id, shotID: shot.id, frames: 4)
        let choice = try await project.prepareChoice(sceneID: scene.id, shotID: shot.id, takeID: take.id)
        for state in [ComputeJob.State.collecting, .failed] {
            take.execution.state = state
            try project.saveTake(take, sceneID: scene.id)
            #expect(take.playableOutput != nil && take.completedMovie == nil)
            await #expect(throws: StudioError.self) {
                try await project.prepareChoice(sceneID: scene.id, shotID: shot.id, takeID: take.id)
            }
            #expect(throws: StudioError.self) { try project.commitChoice(choice) }
            await #expect(throws: StudioError.self) {
                try await project.freezeRepair(
                    parentID: take.id,
                    sceneID: scene.id,
                    shotID: shot.id,
                    operation: .span,
                    frames: 0 ..< 1,
                    change: "Turn"
                )
            }
            #expect(try project.edit(for: scene.id).chosenTakeByShot.isEmpty)
        }
    }

    @Test func missingOrForeignMovieCannotBeChosen() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Window")
        let shot = try #require(scene.shots.first)
        let a = try await ProductionMovieFixture.deliver(in: project, sceneID: scene.id, shotID: shot.id, frames: 4)
        var b = TakeRecord(
            takeID: UUID(),
            shotID: shot.id,
            sceneRevision: scene.revision,
            request: a.request,
            inputs: []
        )
        b.execution.state = .done
        b.outputs = a.outputs
        try project.saveTake(b, sceneID: scene.id)
        await #expect(throws: StudioError.self) {
            try await project.prepareChoice(sceneID: scene.id, shotID: shot.id, takeID: b.id)
        }
        let choice = try await project.prepareChoice(sceneID: scene.id, shotID: shot.id, takeID: a.id)
        try FileManager.default.removeItem(at: choice.output)
        #expect(throws: StudioError.self) { try project.commitChoice(choice) }
        #expect(try project.edit(for: scene.id).chosenTakeByShot.isEmpty)
    }
}
