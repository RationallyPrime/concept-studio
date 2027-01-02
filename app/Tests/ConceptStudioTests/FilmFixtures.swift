@testable import ConceptStudio
import Foundation
import PrevisCore

/// Puts a film in the state a test starts from, without a step in its Undo.
extension ProductionProject {
    func savePlan(_ plan: ShotPlan, sceneID: SceneID, shotID: ShotID) throws {
        try history.save(nil) { film in try film.write(FilmFile.json(plan), to: .plan(sceneID, shotID)) }
    }

    func updatePlacements(for sceneID: SceneID, edit: SceneEdit, placements: [SceneEdit.Placement]) throws {
        var updated = edit
        updated.placements = placements
        try saveEdit(updated, replacing: edit, for: sceneID)
    }
}
