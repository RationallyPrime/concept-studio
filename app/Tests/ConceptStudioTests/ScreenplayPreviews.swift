@testable import ConceptStudio
import Foundation
import PrevisCore
import SwiftUI
import Testing

extension PreviewRenderTests {
    /// The manual's figure, on the practice project.
    func screenplayFigure(_ session: StudioSession, _ project: ProductionProject, _ output: URL) async throws {
        let scene = try #require(project.scenes.first { $0.name == "Rooftop scene" })
        session.production = project
        session.addScreenplay(
            from: ScreenplayTests.fixture.deletingLastPathComponent().appending(path: "City Lights.fountain")
        )
        let script = try #require(session.screenplay.screenplay).script
        let arrival = try #require(scene.shots.first { $0.name == "Arrival" })
        let railing = try #require(scene.shots.first { $0.name == "Railing" })
        let clicks = script.search("CLICK")
        let heading = try #require(script.search("ROOFTOP - DUSK").first)
        let door = try #require(script.search("A door that sticks").first)
        let metal = try #require(script.search("cold metal").first)
        session.editScreenplay { links in
            links.link(heading, to: [.init(sceneID: scene.id)])
            links.link(door, to: [.init(sceneID: scene.id, shotID: arrival.id)])
            links.link(metal, to: [.init(sceneID: scene.id, shotID: railing.id)])
            links.link(clicks[1], to: [.init(sceneID: scene.id, shotID: railing.id)])
        }
        session.screenplay.select(clicks[1] ... clicks[1])
        session.selectScreenplay()
        try await captureWindow(output, "screenplay", StudioRootView(session: session))
        try await captureWindow(
            output, "script-coverage",
            EditorialReviewSheet(session: session, project: project, scene: scene, onClose: {})
        )
    }

    /// The script page on City Lights: a line with a shot, one with none, and links waiting after a rewrite.
    func captureScreenplay(
        project: ProductionProject, session: StudioSession, output: URL, filter: Set<String>,
        captures: inout [[String: String]]
    ) async throws {
        let scene = try #require(project.scenes.first { $0.name == "Rooftop scene" })
        let fixture = ScreenplayTests.fixture.deletingLastPathComponent().appending(path: "City Lights.fountain")
        session.addScreenplay(from: fixture)
        let script = try #require(session.screenplay.screenplay).script
        func passage(_ words: String) throws -> Int {
            try #require(script.search(words).first)
        }
        func shot(_ name: String) throws -> ScreenplayLinks.Target {
            try .init(sceneID: scene.id, shotID: #require(scene.shots.first { $0.name == name }).id)
        }
        let clicks = script.search("CLICK")
        let linked = try [
            (passage("ROOFTOP - DUSK"), [ScreenplayLinks.Target(sceneID: scene.id)]),
            (passage("A door that sticks"), [shot("Arrival")]),
            (passage("She crosses to the railing"), [shot("Railing")]),
            (clicks[1], [shot("Railing"), shot("Look back")]),
            (passage("Nora at the window"), [shot("Café window")]),
        ]
        session.editScreenplay { links in
            for (index, targets) in linked {
                links.link(index, to: targets)
            }
        }
        let line = try passage("She crosses to the railing")
        for (name, index) in [("screenplay", clicks[1]), ("screenplay-gap", clicks[0]), ("screenplay-line", line)] {
            session.screenplay.select(index ... index)
            session.selectScreenplay()
            try await capture(
                name, view: StudioRootView(session: session), output: output, filter: filter, captures: &captures,
                settleFor: .seconds(1)
            )
        }
        try await captureVoice(project, session, output, filter, &captures)
        session.screenplay.words = "CLICK"
        try await capture(
            "screenplay-find", view: StudioRootView(session: session), output: output, filter: filter,
            captures: &captures, settleFor: .seconds(1)
        )
        session.screenplay.words = ""
        let railing = try #require(try project.edit(for: scene.id).placements.first {
            try $0.shotID == shot("Railing").shotID
        })
        session.openCut(scene.id, on: railing.placementID)
        try await capture(
            "screenplay-edit", view: StudioRootView(session: session), output: output, filter: filter,
            captures: &captures, settleFor: .seconds(1)
        )
        let links = try #require(session.screenplay.screenplay)
        try await capture(
            "screenplay-link",
            view: ScreenplayLinkSheet(project: project, screenplay: links, selection: line ... line) { _, _ in },
            output: output, filter: filter, captures: &captures,
            renderSizes: [("sheet", CGSize(width: 560, height: 560))], settleFor: .milliseconds(600)
        )
        var dangling = links
        dangling.link(line, to: links.targets(at: line) + [.init(sceneID: scene.id, shotID: "gone")])
        try await capture(
            "screenplay-missing",
            view: ScreenplayLinkSheet(project: project, screenplay: dangling, selection: line ... line) { _, _ in },
            output: output, filter: filter, captures: &captures,
            renderSizes: [("sheet", CGSize(width: 560, height: 560))], settleFor: .milliseconds(600)
        )
        let file = project.directory.appendingPathComponent("Screenplay/City Lights.fountain")
        let original = try Data(contentsOf: file)
        defer { try? original.write(to: file) }
        let words = try #require(String(data: original, encoding: .utf8))
        try Data(words.replacing("third shove", with: "fourth shove").utf8).write(to: file)
        session.selectScreenplay()
        try await capture(
            "screenplay-review", view: StudioRootView(session: session), output: output, filter: filter,
            captures: &captures, settleFor: .milliseconds(600)
        )
    }

    private func captureVoice(
        _ project: ProductionProject, _ session: StudioSession, _ output: URL, _ filter: Set<String>,
        _ captures: inout [[String: String]]
    ) async throws {
        let nora = try #require(project.characterAssets.first)
        var voiced = project
        _ = try ScreenplayVoiceTests.approve(["That had better not be locked."], for: nora.id, in: &voiced)
        session.production = voiced
        session.editScreenplay { $0.cast("NORA", as: nora.id) }
        let said = try #require(session.screenplay.screenplay?.script.search("better not be locked").first)
        session.screenplay.select(said - 1 ... said)
        try await capture(
            "screenplay-voice", view: StudioRootView(session: session), output: output, filter: filter,
            captures: &captures, settleFor: .milliseconds(600)
        )
    }
}
