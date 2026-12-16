import AppKit
import ConceptCore
@testable import ConceptStudio
import CoreMedia
import PrevisCore
import ShotsMedia
import Testing

@MainActor
@Suite("Storyboard pictures in Edit")
struct SceneBoardsTests {
    @Test(.enabled(if: ShotFrameRenderer.isAvailable))
    func aPlacementWithoutATakeShowsItsOpeningPictureOrTheBlockingItStartsOn() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let catalog = try ContentCatalog.bundled()
        var scene = try project.createScene(named: "Hall")
        var walk = scene.shots[0]
        // A pan, so a frame taken from the wrong place in the shot is a different picture.
        var turned = walk.camera.marks[0]
        turned.id = "turned"
        turned.time = 2
        turned.pan += 60
        walk.camera.marks.append(turned)
        scene.shots[0] = walk
        var reveal = walk
        reveal.id = "reveal"
        scene.shots.append(reveal)

        let red = try picture(.red, in: root)
        var plan = try project.plan(sceneID: scene.id, shot: reveal, scene: scene)
        plan.setSource(.picture(red), for: .first)
        try project.savePlan(plan, sceneID: scene.id, shotID: reveal.id)

        var edit = SceneEdit()
        for shot in [walk.id, walk.id, reveal.id, reveal.id] {
            edit.append(shotID: shot)
        }
        edit.placements[1].inFrame = 60
        edit.placements[3].inFrame = 60
        let cut = try await project.resolveCut(scene: scene, edit: edit)
        #expect(cut.placements.allSatisfy { $0.url == nil })
        #expect(cut.placements.map(\.inFrame) == [0, 60, 0, 60])

        var boards: [UUID: SceneBoard] = [:]
        await SceneBoards.draw(
            Dictionary(uniqueKeysWithValues: cut.placements.map { ($0.id, $0.inFrame) }),
            project: project, scene: scene, edit: edit, catalog: catalog, plateFolder: nil
        ) { boards[$0] = $1 }

        var expected: [Int: Data] = [:]
        await StoryboardFrames.drawKeys(
            scene, shot: walk, frames: [0, 60], catalog: catalog, plateFolder: nil
        ) { expected[$0] = $1.flatMap(pixels) }
        let drawn = try cut.placements.map { try #require(boards[$0.id]) }
        try #require(expected[0] != nil && expected[0] != expected[60])
        #expect(pixels(drawn[0].image) == expected[0])
        #expect(pixels(drawn[1].image) == expected[60])
        // The opening picture stands for frame zero only. A later start is drawn from the blocking.
        #expect(drawn[2].file?.lastPathComponent == "opening.png")
        let colour = NSBitmapImageRep(cgImage: drawn[2].image).colorAt(x: 4, y: 4)?.usingColorSpace(.sRGB)
        #expect((colour?.redComponent ?? 0) > 0.9 && (colour?.greenComponent ?? 1) < 0.3)
        #expect(drawn[3].file == nil && pixels(drawn[3].image) == expected[60])

        // A drawing overtaken by a newer one must not deliver its picture late.
        let overtaken = Task {
            var late = 0
            await SceneBoards.draw(
                [cut.placements[2].id: 0, cut.placements[3].id: 60], project: project, scene: scene, edit: edit,
                catalog: catalog, plateFolder: nil
            ) { _, _ in late += 1 }
            return late
        }
        overtaken.cancel()
        #expect(await overtaken.value == 0)

        // A picture that has gone missing falls back to the blocking.
        try FileManager.default.removeItem(at: root.appendingPathComponent(red))
        await SceneBoards.draw(
            [cut.placements[2].id: 0], project: project, scene: scene, edit: edit, catalog: catalog, plateFolder: nil
        ) { boards[$0] = $1 }
        #expect(boards[cut.placements[2].id]?.file == nil)
    }

    /// The board moves with the cut: the shot's own frame at the playhead, the newest one asked for, and none once the
    /// cut has moved on.
    @Test(.enabled(if: ShotFrameRenderer.isAvailable))
    func aBoardFollowsThePlayheadAndAChosenPictureStays() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let catalog = try ContentCatalog.bundled()
        var scene = try project.createScene(named: "Hall")
        var turned = scene.shots[0].camera.marks[0]
        turned.id = "turned"
        turned.time = 2
        turned.pan += 60
        scene.shots[0].camera.marks.append(turned)
        let shot = scene.shots[0]
        var edit = SceneEdit()
        edit.append(shotID: shot.id)
        edit.append(shotID: shot.id)
        edit.placements[0].outFrameExclusive = 20
        edit.placements[1].inFrame = 10
        edit.placements[1].outFrameExclusive = 50
        let cut = try await project.resolveCut(scene: scene, edit: edit)
        let first = cut.placements[0], second = cut.placements[1]

        var expected: [Int: CGImage] = [:]
        await StoryboardFrames.drawKeys(
            scene, shot: shot, frames: [0, 10, 35], catalog: catalog, plateFolder: nil
        ) { expected[$0] = $1 }
        let start = try #require(expected[0]), later = try #require(expected[10])
        var boards = [
            first.id: SceneBoard(image: start, file: nil), second.id: SceneBoard(image: later, file: nil),
        ]
        func wanted(_ frame: Int) -> SceneBoardPlayback.Frame? {
            SceneBoards.moving(
                at: TakeReviewTiming.shotTime(frame), cut: cut, edit: edit, boards: boards, sceneRevision: 1
            )
        }
        #expect(wanted(0) == nil && wanted(20) == nil)
        #expect(wanted(19)?.index == 19 && wanted(19)?.placement == first.id)
        #expect(wanted(21)?.index == 11 && wanted(45)?.index == 35 && wanted(45)?.placement == second.id)

        let playback = SceneBoardPlayback()
        var made = 0
        func play(_ frame: Int?) {
            playback.show(frame.flatMap(wanted)) { _ in
                made += 1
                return (try? ShotFrameRenderer()).flatMap {
                    StoryboardFrames.Drawer(scene, shot: shot, catalog: catalog, plates: nil, renderer: $0)
                }
            }
        }
        for frame in 21 ... 45 {
            play(frame)
        }
        await playback.settle()
        #expect(playback.shown?.frame == wanted(45) && made == 1)
        #expect(try pixels(#require(playback.shown).image) == pixels(#require(expected[35])))
        #expect(try pixels(later) != pixels(#require(expected[35])))

        // A frame still being drawn when the cut moves on is never shown.
        play(44)
        await Task.yield()
        play(nil)
        await playback.settle()
        #expect(playback.shown == nil)

        // A take has arrived for the second part, and its old board is still held. The movie is shown, not the board.
        let take = SceneCut.Source(
            url: root.appendingPathComponent("take.mov"), span: second.range, size: cut.size,
            frameDuration: cut.frameDuration, hasAudio: false
        )
        let filmed = SceneCut(
            name: cut.name, size: cut.size, frameDuration: cut.frameDuration,
            placements: [first, .init(
                id: second.id, name: second.name, source: take, range: second.range, frameCount: second.frameCount,
                inFrame: second.inFrame, outFrameExclusive: second.outFrameExclusive
            ), cut.placements[0]]
        )
        func beside(_ frame: Int) -> SceneBoardPlayback.Frame? {
            SceneBoards.moving(
                at: TakeReviewTiming.shotTime(frame), cut: filmed, edit: edit, boards: boards, sceneRevision: 1
            )
        }
        #expect(beside(19)?.index == 19 && beside(21) == nil && beside(45) == nil && beside(65)?.index == 5)

        boards[second.id] = SceneBoard(image: later, file: root.appendingPathComponent("opening.png"))
        #expect(wanted(45) == nil)
    }

    /// The scene can change again before its drawing starts, or while a frame of the old one is being drawn.
    @Test(.enabled(if: ShotFrameRenderer.isAvailable), arguments: [false, true])
    func aChangedSceneIsDrawnFromItsNewestVersion(started: Bool) async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let catalog = try ContentCatalog.bundled()
        let old = try project.createScene(named: "Hall")
        var new = old
        new.shots[0].camera.marks[0].tilt += 20
        var expected: [CGImage] = []
        for scene in [old, new] {
            await StoryboardFrames.drawKeys(
                scene, shot: scene.shots[0], frames: [5], catalog: catalog, plateFolder: nil
            ) { if let image = $1 { expected.append(image) } }
        }
        try #require(expected.count == 2 && pixels(expected[0]) != pixels(expected[1]))

        let playback = SceneBoardPlayback(), placement = UUID()
        func show(_ scene: PrevisScene, revision: Int) {
            let shot = scene.shots[0]
            playback.show(.init(placement: placement, shot: shot.id, sceneRevision: revision, index: 5)) { _ in
                (try? ShotFrameRenderer()).flatMap {
                    StoryboardFrames.Drawer(scene, shot: shot, catalog: catalog, plates: nil, renderer: $0)
                }
            }
        }
        show(old, revision: 1)
        if started { await Task.yield() }
        show(new, revision: 2)
        await playback.settle()
        #expect(playback.shown?.frame.sceneRevision == 2)
        #expect(try pixels(#require(playback.shown).image) == pixels(expected[1]))
    }

    /// Edit keeps its playback while it is open. What a drawing needed from the project must go when it ends.
    @Test(arguments: [false, true])
    func aFinishedOrAbandonedDrawingHoldsNothing(abandoned: Bool) async {
        final class Project {}
        let playback = SceneBoardPlayback()
        weak var held: Project?
        do {
            let project = Project()
            held = project
            playback.show(.init(placement: UUID(), shot: "shot", sceneRevision: 1, index: 3)) { [project] _ in
                _ = project
                return nil
            }
        }
        #expect(held != nil)
        if abandoned { playback.show(nil) { _ in nil } } else { await playback.settle() }
        #expect(held == nil)
        await playback.settle()
    }

    @Test func openingAPlacementGoesToItsStagingAtTheFrameOnScreenOrToItsTakes() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = makeTestSession(preferences: preferences.defaults)
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Hall")
        var cup = scene.shots[0]
        cup.id = "cup"
        cup.camera.marks[0].id = "cup_camera"
        scene.shots.append(cup)
        try ShotsDocumentFile.save(
            .init(version: ShotsDocument.currentVersion, scenes: [scene]), to: project.shotsURL(for: scene.id)
        )
        try project.reloadScenes()
        let take = try await ProductionMovieFixture.deliver(
            in: project, sceneID: scene.id, shotID: cup.id, frames: 9
        )
        var edit = SceneEdit()
        edit.chosenTakeByShot[cup.id] = take.id.uuidString
        for shot in scene.shots + [scene.shots[0]] {
            edit.append(shotID: shot.id)
        }
        edit.placements[2].inFrame = 40
        edit.placements[2].outFrameExclusive = 60
        try project.saveEdit(edit, replacing: .init(), for: scene.id)
        let cut = try await project.resolveCut(scene: scene, edit: edit)
        session.production = project
        session.openScene(scene.id, edit: true)

        let board = cut.placements[2]
        session.openShot(of: board, at: board.offset + CMTime(value: 7, timescale: 24), in: scene, edit: edit)
        #expect(session.showsSteps(for: scene.shots[0].id, in: scene.id) && session.shotStep == .staging)
        #expect(session.sceneShots?.playhead == 47)
        // The very end of a placement is its last frame, not the one the trim took away.
        session.openShot(of: board, at: board.offset + board.duration, in: scene, edit: edit)
        #expect(session.sceneShots?.playhead == 59)
        // Selected, with the playhead still earlier in the cut.
        session.openShot(of: board, at: .zero, in: scene, edit: edit)
        #expect(session.sceneShots?.playhead == 40)

        session.openShot(of: cut.placements[1], at: cut.placements[1].offset, in: scene, edit: edit)
        #expect(session.showsSteps(for: cup.id, in: scene.id) && session.shotStep == .takes)
        #expect(try project.edit(for: scene.id) == edit)
    }

    private func pixels(_ image: CGImage) -> Data? {
        image.dataProvider?.data as Data?
    }

    private func picture(_ colour: NSColor, in root: URL) throws -> String {
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 32, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        colour.setFill()
        NSRect(x: 0, y: 0, width: 32, height: 32).fill()
        NSGraphicsContext.restoreGraphicsState()
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: root.appendingPathComponent("opening.png"))
        return "opening.png"
    }
}
