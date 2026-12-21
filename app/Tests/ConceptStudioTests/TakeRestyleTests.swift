import AVFoundation
import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

@MainActor @Suite("Restyle a chosen take")
struct TakeRestyleTests {
    @Test func edgesMoveWithTheSourceInsteadOfPassingThroughTheImage() async throws {
        let root = temporaryTestDirectory("restyle-motion")
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Crossing")
        let shot = try #require(scene.shots.first)
        let source = try await ProductionMovieFixture.deliver(
            in: project, sceneID: scene.id, shotID: shot.id, frames: 48
        )
        let output = try #require(source.completedMovie)
        let ref = RestyleSource(shotID: shot.id, takeID: source.id, digest: output.digest)
        let input = try await ref.guide(project: project, sceneID: scene.id, frames: 48, temporary: root)
        let url = root.appendingPathComponent(input.retainedPath)
        func outline(_ frame: Int) async throws -> [Bool] {
            let time = CMTime(value: Int64(frame), timescale: 24)
            let image = try await MediaEditor.frame(url: url, at: time, pixels: 0).image
            let bytes = try PerformanceComposite.pixels(ofFrame: image, width: image.width, height: image.height)
            let mask = stride(from: 0, to: bytes.count, by: 4).map { bytes[$0] > 128 }
            let bright = mask.filter(\.self).count
            #expect(bright > 0 && bright < mask.count / 2)
            return mask
        }
        let early = try await outline(3)
        let late = try await outline(39)
        #expect(early != late)
    }

    @Test func draftPinsTheMovieAndFreezesASilentControlWithoutReplacingTheCut() async throws {
        let root = temporaryTestDirectory("restyle")
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Landing")
        let shot = try #require(scene.shots.first)
        let source = try await ProductionMovieFixture.deliver(
            in: project, sceneID: scene.id, shotID: shot.id, frames: 124
        )
        let original = try project.edit(for: scene.id)
        let look = "Hand-painted gouache"
        func prepare() throws -> TakeDraft {
            try project.restyleDraft(from: source, in: scene, style: look) { _ in throw CancellationError() }
        }
        #expect(throws: (any Error).self) { try prepare() }
        var chosen = original
        chosen.chosenTakeByShot[shot.id] = source.id.uuidString
        try project.saveEdit(chosen, replacing: original, for: scene.id)
        var draft = try prepare()
        draft.plan.writtenShot = "A small boat rows out."
        #expect(draft.shot.id != shot.id)
        #expect(draft.plan.restyle?.takeID == source.id)
        #expect(draft.plan.fixedSeed == source.request.seed)
        #expect(draft.plan.source(for: .first) == .none)
        #expect(draft.plan.source(for: .last) == .none)
        scene.shots.append(draft.shot)
        scene.blocking.append(draft.blocking)
        try ShotsDocumentFile.save(
            ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene]), to: project.shotsURL(for: scene.id)
        )
        try project.reloadScenes()
        try project.savePlan(draft.plan, sceneID: scene.id, shotID: draft.shot.id)
        let saved = try project.plan(sceneID: scene.id, shot: draft.shot, scene: scene)
        #expect(saved.restyle == draft.plan.restyle)
        let take = try await project.freezeTake(
            scene: scene, shot: draft.shot, plan: saved, catalog: .bundled()
        ) { _ in
            throw CancellationError()
        }
        let guide = try #require(take.inputs.first { $0.role == RestyleSource.edgeRole })
        #expect(take.request.branches.contains(.controlVideo))
        #expect(take.request.controls[ShotPlan.style.fieldID] == .string(look))
        #expect(take.controlInput == guide)
        #expect(take.sentGuide == nil)
        #expect(take.request.controls["102.strength"] == .double(0.85))
        let filename = URL(fileURLWithPath: guide.retainedPath).lastPathComponent
        #expect(take.request.controls["100.video"] == .string(filename))
        let playback = try await project.rehearsal(for: take, scene: scene, shot: draft.shot, temporary: root)
        #expect(playback.source == .edges)
        let url = root.appendingPathComponent(guide.retainedPath)
        #expect(try RunArtifacts.sha256(of: url) == guide.digest)
        let media = try await TakeMedia.measure(url)
        #expect(media.frameCount == 124 && TakeRepair.onShotGrid(media))
        let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .audio)
        #expect(tracks.isEmpty)
        #expect(try project.edit(for: scene.id) == chosen)
        let ref = try #require(saved.restyle)
        await #expect(throws: (any Error).self) {
            try await ref.guide(project: project, sceneID: scene.id, frames: 120, temporary: root)
        }
    }
}
