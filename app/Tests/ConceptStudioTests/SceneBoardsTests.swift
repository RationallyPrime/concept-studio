import AppKit
import ConceptCore
@testable import ConceptStudio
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

        // A picture that has gone missing falls back to the blocking.
        try FileManager.default.removeItem(at: root.appendingPathComponent(red))
        await SceneBoards.draw(
            [cut.placements[2].id: 0], project: project, scene: scene, edit: edit, catalog: catalog, plateFolder: nil
        ) { boards[$0] = $1 }
        #expect(boards[cut.placements[2].id]?.file == nil)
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
