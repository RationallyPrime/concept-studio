@testable import ConceptStudio
import Foundation
import PrevisCore

/// Puts a film in the state a test starts from, without a step in its Undo.
extension ProductionProject {
    func savePlan(_ plan: ShotPlan, sceneID: SceneID, shotID: ShotID) throws {
        try history.save(nil) { film in try film.write(FilmFile.json(plan), to: .plan(sceneID, shotID)) }
    }

    /// A change to a shot as its page saves it, with a step in the film's Undo.
    func editPlan(_ shot: Shot, in scene: PrevisScene, _ change: (inout ShotPlan) -> Void) throws {
        let base = try plan(sceneID: scene.id, shot: shot)
        var updated = base
        change(&updated)
        try savePlan(updated, replacing: base, for: shot, in: scene)
    }

    func updatePlacements(for sceneID: SceneID, edit: SceneEdit, placements: [SceneEdit.Placement]) throws {
        var updated = edit
        updated.placements = placements
        try saveEdit(updated, replacing: edit, for: sceneID)
    }
}
