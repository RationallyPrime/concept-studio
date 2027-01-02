import AVFoundation
import Foundation
import PrevisCore
import ShotsMedia
import SwiftUI

/// A repair the director accepted into the cut from a note, with the edit it replaced.
struct DirectorRepairChoice {
    let sceneID: SceneID
    let original: SceneEdit
    let edit: SceneEdit
    let cut: SceneCut

    @MainActor func undo(in project: ProductionProject) throws {
        try project.takeBack(edit, to: original, for: sceneID, as: "Put take back")
    }
}

extension DirectorNote {
    /// Repairs made from the exact movie in this placement, newest last.
    func repairs(in project: ProductionProject) throws -> [TakeRecord] {
        try project.readableTakes(sceneID: sceneID, shotID: current.take.shotID).takes.filter {
            $0.parentTakeID == current.take.id
                && $0.repair?.sourceDigest == current.take.completedMovie?.digest
        }
    }

    /// Put a delivered repair in the cut. The trims stay, because a repair has its source’s frames.
    @MainActor func choose(
        _ repairID: UUID, scene: PrevisScene, cut: SceneCut, in project: ProductionProject
    ) async throws -> DirectorRepairChoice {
        try project.requireWritableScene(sceneID)
        try requireCurrent(current.frames, in: project)
        guard let child = try repairs(in: project).first(where: { $0.id == repairID }),
              let output = child.completedMovie, let media = output.media, child.repair?.accepts(media) == true else {
            throw StudioError.message("Wait for a complete repair of this take before using it.")
        }
        let original = try project.edit(for: sceneID)
        let choice = try await project.prepareChoice(
            sceneID: sceneID, shotID: current.take.shotID, takeID: repairID
        )
        // The choice read the edit after loading the movie. Undo restores the one read before it.
        guard choice.original == original else {
            throw StudioError.message("The edit changed while the repair was checked. Use it again.")
        }
        guard try RunArtifacts.sha256(of: choice.output) == output.digest else {
            throw StudioError.message("Restore the delivered repair before using it.")
        }
        guard choice.proposed.placements == original.placements else {
            throw StudioError.message("This repair would change the cut’s trims. Choose it in Take review.")
        }
        try project.commitChoice(choice, as: "Use repair")
        let edit = try project.edit(for: sceneID)
        do {
            let repaired = try await project.resolveCut(scene: scene, edit: edit).withCanvas(cut.size)
            return DirectorRepairChoice(sceneID: sceneID, original: original, edit: edit, cut: repaired)
        } catch {
            try project.takeBack(edit, to: original, for: sceneID, as: "Put take back")
            throw error
        }
    }
}

/// The source and a repair at the same frame, with the decision to use it.
struct DirectorRepairReview: View {
    let project: ProductionProject
    let note: DirectorNote
    let repair: TakeRecord
    let cutChanged: Bool
    let working: Bool
    let use: () -> Void
    @State private var frame: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(repair.repair?.title ?? "Repair").font(.headline)
            Text(repair.repair?.change ?? "").font(.callout)
            if let marked = repair.repair?.frames, let url, let media = repair.completedMovie?.media {
                let shown = frame ?? marked.lowerBound
                HStack {
                    picture("Now", url: note.current.url, time: note.current.media.time(ofSourceFrame: shown))
                    picture("Repaired", url: url, time: media.time(ofSourceFrame: shown))
                }
                if marked.count > 1 {
                    Stepper(
                        "Frame \(shown)",
                        value: Binding(get: { shown }, set: { frame = $0 }),
                        in: marked.lowerBound ... (marked.upperBound - 1)
                    ).monospacedDigit()
                }
                if let next = repair.repair?.next {
                    Text("Then: \(next) The pause is checked again on the repaired take.").font(.caption)
                }
                if cutChanged {
                    Text("Undo the changes to the cut first. They were made for the take you have now.").font(.callout)
                } else {
                    Button("Use this repair") { use() }.buttonStyle(.borderedProminent).disabled(working)
                    Text("Puts it in the cut with the same trims. To compare in motion, open Take review.")
                        .font(.caption)
                }
            } else {
                Text(status).font(.callout)
            }
            Divider()
        }
    }

    private var url: URL? {
        guard let output = repair.completedMovie else { return nil }
        return try? project.reviewMovieURL(output, sceneID: note.sceneID, shotID: repair.shotID, takeID: repair.id)
    }

    private var status: String {
        repair.execution.state == .failed ? "This repair failed. " + (repair.execution.failure ?? "See Compute.")
            : "Not delivered yet. You can close this note and come back."
    }

    private func picture(_ title: String, url: URL, time: CMTime) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            PhotoView(url: url, time: time)
                .frame(maxWidth: .infinity).frame(height: 130).background(.black)
            Text(title).font(.caption.bold())
        }
    }
}
