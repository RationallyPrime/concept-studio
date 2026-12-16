@testable import ConceptStudio
import Foundation
import Testing

extension PreviewRenderTests {
    func captureTakeReview(
        project: ProductionProject, session: StudioSession, output: URL, filter: Set<String>,
        captures: inout [[String: String]]
    ) async throws {
        let names: Set = ["production-take-review", "production-take-rehearsal", "production-take-excerpt"]
        guard filter.isEmpty || !filter.isDisjoint(with: names) else { return }
        let scene = try #require(project.scenes.first { $0.name == "Rooftop scene" })
        let shot = try #require(scene.shots.dropFirst().first)
        let takes = try project.takes(sceneID: scene.id, shotID: shot.id)
        let selected = try #require(takes.last)
        try await capture(
            "production-take-review",
            view: TakeReview(
                session: session,
                project: project,
                scene: scene,
                shot: shot,
                takes: takes,
                selectedTakeID: selected.id,
                onClose: {},
                onChoose: { _ in }
            ),
            output: output, filter: filter, captures: &captures, settleFor: .seconds(1)
        )
        // The same take beside the pose guide it was sent.
        let guide = output.appendingPathComponent("pose.mp4")
        defer { try? FileManager.default.removeItem(at: guide) }
        let sent = try #require(selected.playableOutput)
        try FileManager.default.copyItem(at: project.directory.appendingPathComponent(sent.relativePath), to: guide)
        var rehearsed = selected
        try rehearsed.inputs.append(project.retainTakeInput(
            guide, role: "controlVideo", slot: "controlVideo", sourceID: nil, socket: nil
        ))
        rehearsed.cues = [
            .init(frame: 24, label: "Elin · stand"), .init(frame: 60, label: "Jon · walk"),
            .init(frame: 96, label: "Camera · mark 2"),
        ]
        try await capture(
            "production-take-rehearsal",
            view: TakeReview(
                session: session, project: project, scene: scene, shot: shot, takes: [rehearsed],
                selectedTakeID: rehearsed.id, onClose: {}, onChoose: { _ in }
            ),
            output: output, filter: filter, captures: &captures, settleFor: .seconds(2)
        )
        try await capture(
            "production-take-excerpt",
            view: TakeExcerptSheet(
                session: session, project: project, sceneID: scene.id, take: selected,
                takeName: "Take 3", name: "Arrival take 3", frame: 24, marked: 24 ... 71, audioTrack: 0
            ).instantPrintGround(),
            output: output, filter: filter, captures: &captures
        )
    }
}
