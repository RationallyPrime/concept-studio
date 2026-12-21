import AppKit
import ConceptCore
@testable import ConceptStudio
import CoreMedia
import PDFKit
import PrevisCore
import ShotsMedia
import Testing

@MainActor
@Suite("Storyboard on paper")
struct StoryboardDocumentTests {
    /// One chosen take used twice, and a second shot without a take.
    private func scene(in root: URL) async throws -> (ProductionProject, PrevisScene, SceneEdit) {
        let f = try await ProductionMovieFixture.repeatedTake(at: root)
        var scene = try #require(f.project.scenes.first)
        scene.shots[0].notes.description = "Nora crosses to the window."
        scene.shots[0].dialogue = [
            DialogueLine(id: "a", startFrame: 1, text: "Is it still there?"),
            DialogueLine(id: "b", startFrame: 4, text: "Don’t look down."),
        ]
        var second = scene.shots[0]
        second.id = "second"
        second.name = "The street"
        second.dialogue = []
        scene.shots.append(second)
        // Setup's words replace Blockout's notes on the board.
        var plan = try f.project.plan(sceneID: scene.id, shot: scene.shots[0], scene: scene)
        plan.writtenShot = "Nora leans out over the street."
        plan.controls[H3CockpitFieldAddress(node: "35", input: "soundscape").fieldID] = .string("Wind.")
        try f.project.savePlan(plan, sceneID: scene.id, shotID: scene.shots[0].id)
        var edit = try f.project.edit(for: f.sceneID)
        edit.append(shotID: second.id)
        return (f.project, scene, edit)
    }

    @Test func eachBoardShowsThePictureAndTheWordsItsOwnPlacementPlays() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var (project, scene, edit) = try await scene(in: root)
        edit.placements[1].crop = SceneCrop(x: 0, y: 0, width: 0.5, height: 1)
        let cut = try await project.resolveCut(scene: scene, edit: edit)
        let document = try await project.storyboard(
            of: cut, scene: scene, edit: edit, catalog: .bundled(), plateFolder: nil
        )
        let panels = document.panels
        #expect(panels.map(\.start) == [0, 4, 6] && panels.map(\.length) == [4, 2, scene.shots[1].frameCount])
        // The placements play frames 2–5 and 1–2 of the take, and each has the line that starts in them.
        #expect(panels.map { $0.lines.map(\.text) } == [["Don’t look down."], ["Is it still there?"], []])
        // The fixture writes its frame number across the picture in four bands, lowest digit on the left.
        #expect(try bands(#require(panels[0].picture), count: 4) == [false, true, false, false])
        let cropped = try #require(panels[1].picture)
        #expect(try bands(cropped, count: 2) == [true, false])
        // Half the width fills the frame, as it does in the movie.
        #expect(abs(Double(cropped.width) / Double(cropped.height) - document.aspect) < 0.1)
        #expect(panels[0].action == "Nora leans out over the street." && panels[0].sound == "Wind.")
        #expect(panels[2].action == "Nora crosses to the window.")
        #expect(panels[0].stand == nil && panels[2].stand != nil)

        // A take that has gone missing still leaves a board, and the others are unaffected.
        let movie = try #require(cut.placements.first?.url)
        try Data("not a movie".utf8).write(to: movie)
        let damaged = try await project.storyboard(
            of: cut, scene: scene, edit: edit, catalog: .bundled(), plateFolder: nil
        )
        #expect(damaged.panels.count == 3 && damaged.panels[0].picture == nil)
        #expect(damaged.panels[0].stand == "the take’s picture could not be read")
    }

    @Test(arguments: [16.0 / 9, 9.0 / 16])
    func everyWordReachesThePaperHoweverLongTheDirectionIs(aspect: Double) throws {
        let long = (1 ... 90).map { "word\($0)" }.joined(separator: " ")
        let panels = (0 ..< 8).map { index in
            StoryboardDocument.Panel(
                name: "Shot \(index)", start: index * 48, length: 48,
                action: index == 1 ? long : "Short.", lines: [("Nora", "Line number \(index).")]
            )
        }
        for paper in [StoryboardDocument.a4, StoryboardDocument.letter] {
            let document = StoryboardDocument(
                title: "Roof", production: "City", panels: panels, aspect: aspect, paper: paper
            )
            let pdf = try #require(try PDFDocument(data: document.pdf()))
            let words = try Set(#require(pdf.string).split(whereSeparator: \.isWhitespace).map(String.init))
            #expect((1 ... 90).allSatisfy { words.contains("word\($0)") })
            for index in 0 ..< 8 {
                #expect(pdf.string?.contains("Line number \(index).") == true)
            }
            let size = try #require(pdf.page(at: 0)).bounds(for: .mediaBox).size
            #expect(size == paper)
        }
    }

    @Test(arguments: [16.0 / 9, 9.0 / 16])
    func wordsLongerThanAPageGoOnInTheNextBoard(aspect: Double) throws {
        let endless = (1 ... 900).map { "word\($0)" }.joined(separator: " ")
        let lines = (1 ... 150).map { (speaker: "Nora", text: "Line\($0) of many.") }
        let document = StoryboardDocument(
            title: "Roof", production: "City",
            panels: [
                .init(name: "Long", start: 0, length: 48, action: endless, lines: lines),
                .init(name: "Next", start: 48, length: 48, action: "Short."),
            ],
            aspect: aspect, paper: StoryboardDocument.a4
        )
        let text = try #require(try PDFDocument(data: document.pdf())?.string)
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        #expect(words.filter { $0.hasPrefix("word") } == (1 ... 900).map { "word\($0)" })
        #expect(words.compactMap { $0.firstMatch(of: /Line\d+/).map { String($0.output) } }
            == (1 ... 150).map { "Line\($0)" })
        #expect(text.contains("1 · Long, continued") && text.contains("2 · Next") && text.contains("2 boards"))
    }

    /// 60 frames a second does not line up with the shot's 24.
    @Test func aLineBelongsToThePlacementThatPlaysItsMoment() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (project, scene, edit) = try await scene(in: root)
        let cut = try await project.resolveCut(scene: scene, edit: edit)
        var spoken = scene
        spoken.shots[0].dialogue = [
            DialogueLine(id: "a", startFrame: 0, text: "Before."),
            DialogueLine(id: "b", startFrame: 1, text: "During."),
        ]
        let whole = cut.placements[0]
        var fast = SceneCut.Placement(
            id: whole.id, name: whole.name, source: whole.source, range: whole.range,
            frameCount: 6, inFrame: 1, outFrameExclusive: 3
        )
        fast.frameTimes = (0 ... 6).map { CMTime(value: $0, timescale: 60) }
        let document = try await project.storyboard(
            of: SceneCut(name: cut.name, size: cut.size, frameDuration: cut.frameDuration, placements: [fast]),
            scene: spoken, edit: edit, catalog: .bundled(), plateFolder: nil
        )
        #expect(document.panels[0].lines.map(\.text) == ["During."])
    }

    private func bands(_ image: CGImage, count: Int) throws -> [Bool] {
        let bitmap = NSBitmapImageRep(cgImage: image)
        return try (0 ..< count).map { band in
            let x = (2 * band + 1) * image.width / (2 * count)
            let colour = try #require(bitmap.colorAt(x: x, y: image.height / 2)?.usingColorSpace(.sRGB))
            return colour.greenComponent > 0.5
        }
    }
}
