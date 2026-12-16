import AVFoundation
import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

/// A production handed to someone else has to work from its new folder, with nothing left at the old one.
@MainActor
struct PortableProductionTests {
    @Test func aMovedProductionComparesTakesRecutsAndExportsWithoutItsFirstFolder() async throws {
        let first = temporaryTestDirectory("portable-before-\(UUID().uuidString)")
        let second = temporaryTestDirectory("portable-after")
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        let fixture = try ReferenceSheetFixture.makeTwoPeopleOutfitAndPlate(at: first)
        let (scene, shot) = (fixture.scene, fixture.shot)
        let draft = fixture.project.suggestedReferenceSheetDraft(scene: scene, shot: shot, plan: fixture.plan)
        _ = try fixture.project.approveReferenceSheet(scene: scene, shot: shot, plan: fixture.plan, draft: draft)
        try fixture.project.savePlan(fixture.plan, sceneID: scene.id, shotID: shot.id)
        let long = try await ProductionMovieFixture.deliver(
            in: fixture.project, sceneID: scene.id, shotID: shot.id, frames: 9
        )
        let short = try await ProductionMovieFixture.deliver(
            in: fixture.project, sceneID: scene.id, shotID: shot.id, frames: 4
        )
        try await fixture.project.commitChoice(
            fixture.project.prepareChoice(sceneID: scene.id, shotID: shot.id, takeID: long.id)
        )
        try fixture.project.addToScene(shotID: shot.id, sceneID: scene.id)
        var edit = try fixture.project.edit(for: scene.id)
        let untrimmed = edit
        try edit.trim(edit.placements[0].placementID, first: 1, last: 6, frameCount: 9)
        try fixture.project.saveEdit(edit, replacing: untrimmed, for: scene.id)

        try FileManager.default.moveItem(at: first, to: second)
        // The project is named after its folder, so only the name with a slash before it is a saved path.
        let leaks = try #require(FileManager.default.enumerator(at: second, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }
            .filter { (try? Data(contentsOf: $0))?.range(of: Data("/\(first.lastPathComponent)".utf8)) != nil }
        #expect(leaks.isEmpty, "\(leaks.map(\.lastPathComponent))")

        let moved = try ProductionProject.open(at: second)
        #expect(moved.brokenScenes.isEmpty && moved.assets == fixture.project.assets)
        let movedScene = try #require(moved.scenes.first { $0.id == scene.id })
        let movedShot = try #require(movedScene.shots.first { $0.id == shot.id })
        let movedPlan = try moved.plan(sceneID: scene.id, shot: movedShot)
        #expect(movedPlan == fixture.plan)
        let sheet = try #require(try moved.referenceSheet(sceneID: scene.id, shotID: shot.id)?.approved)
        #expect(moved.validateApprovedReferenceSheet(
            sheet, scene: movedScene, shot: movedShot, plan: movedPlan
        ).isEmpty)
        #expect(try moved.takes(sceneID: scene.id, shotID: shot.id).count { $0.completedMovie != nil } == 2)

        let cut = try await moved.resolveCut(scene: movedScene, edit: moved.edit(for: scene.id))
        #expect(cut.placements.allSatisfy { $0.issue == nil } && cut.duration == TakeReviewTiming.shotTime(6))
        // Choose the other take and export that edit, all from the new folder.
        try await moved.commitChoice(moved.prepareChoice(sceneID: scene.id, shotID: shot.id, takeID: short.id))
        let recut = try await moved.resolveCut(scene: movedScene, edit: moved.edit(for: scene.id))
        #expect(recut.placements.first?.url?.path.contains(short.id.uuidString) == true)
        let exported = try await SceneExport.write(
            recut, mode: .fcpxml, codec: .proRes, gainDB: 0, allowGaps: false, to: second
        )
        #expect(FileManager.default.fileExists(atPath: exported.path))
        #expect(!FileManager.default.fileExists(atPath: first.path))
    }
}
