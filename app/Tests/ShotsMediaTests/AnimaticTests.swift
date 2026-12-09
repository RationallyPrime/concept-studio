import AVFoundation
import PrevisCore
@testable import ShotsMedia
import Testing

@MainActor
struct AnimaticTests {
    @Test(.enabled(if: renderingEnabled), arguments: [false, true])
    func threeShotCutsUseTheirExactFrameBoundaries(burnIn: Bool) async throws {
        let catalog = try ContentCatalog.bundled()
        var scene = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first)
        let source = try #require(scene.shots.first)
        let lengths = [3, 2, 4]
        scene.shots = lengths.enumerated().map { index, length in
            var shot = source
            shot.id = "shot-\(index)"
            shot.name = "Shot \(index + 1)"
            shot.editFrameCount = length
            shot.camera.marks = Array(shot.camera.marks.prefix(1))
            shot.camera.marks[0].position.x += Double(index) * 3
            if index == 2 { shot.canvas = ShotCanvas(width: 384, height: 256) }
            return shot
        }
        let directory = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try await AnimaticExporter(catalog: catalog).export(
            scene: scene, burnIn: burnIn, to: directory, progress: { _ in }
        )
        let video = url.appendingPathComponent("animatic.mp4")
        let actual = try await VideoInspector.facts(video)
        let list = try JSONDecoder().decode(
            PrevisCutList.self, from: Data(contentsOf: url.appendingPathComponent("cut-list.json"))
        )
        #expect(list.frameRate == 24)
        #expect(list.cuts == [
            PrevisCut(shotID: "shot-0", startFrame: 0, endFrame: 3),
            PrevisCut(shotID: "shot-1", startFrame: 3, endFrame: 5),
            PrevisCut(shotID: "shot-2", startFrame: 5, endFrame: 9),
        ])
        #expect(actual.frameCount == 9)
        #expect(actual.presentationTimes == (0 ..< 9).map { CMTime(value: CMTimeValue($0), timescale: 24) })
        #expect(list.cut(at: 3)?.shotID == "shot-1")
        #expect(list.cut(at: 5)?.shotID == "shot-2")
        #expect(list.cut(at: 9) == nil)
        #expect(actual.width == source.canvas.width && actual.height == source.canvas.height)

        // The landscape shot starts at frame five. Its black lower margin isolates the optional white lettering.
        let before = try await Pixels(CleanVideoTests.decodedFrame(video, at: 4))
        let after = try await Pixels(CleanVideoTests.decodedFrame(video, at: 5))
        let (red, green, blue) = before.rgb(before.width - 8, before.height - 8)
        #expect(red + green + blue > 30)
        let (r, g, b) = after.rgb(after.width - 8, after.height - 8)
        #expect(r + g + b < 15)
        let hasLettering = (after.height - 32 ..< after.height).contains { y in
            (0 ..< after.width).contains { x in
                let (r, g, b) = after.rgb(x, y)
                return r + g + b > 450
            }
        }
        #expect(hasLettering == burnIn)
    }

    @Test func burnInAndLetterboxingPreserveTheOrientationOfTheShot() throws {
        let shot = try PassDrawing.image(size: PixelSize(width: 128, height: 64)) { context in
            context.setFillColor(CGColor(gray: 0.75, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 128, height: 32))
            context.setFillColor(CGColor(gray: 0.25, alpha: 1))
            context.fill(CGRect(x: 0, y: 32, width: 128, height: 32))
        }
        let canvas = ShotCanvas(width: 256, height: 256)
        let label = AnimaticExporter.label("Reverse", frame: 24 * 3661 + 23)
        #expect(label == "Reverse  01:01:01:23")
        for burnIn in [false, true] {
            let pixels = try Pixels(PassDrawing.image(size: canvas.pixelSize) { context in
                AnimaticExporter.draw(shot, in: canvas, using: context, label: burnIn ? label : nil)
            })
            #expect(pixels.rgb(128, 32).0 == 0)
            #expect(pixels.rgb(128, 96).0 > pixels.rgb(128, 160).0)
            let hasText = (224 ..< 256).contains { y in (0 ..< 256).contains { x in pixels.rgb(x, y).0 > 150 } }
            #expect(hasText == burnIn)
        }
    }

    @Test func rejectsAnEmptySceneBeforePublishingAnything() async throws {
        var scene = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first)
        scene.shots = []
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let exporter = try AnimaticExporter(catalog: ContentCatalog.bundled())
        await #expect(throws: ShotsMediaError("Add a shot to export this scene.")) {
            try await exporter.export(scene: scene, burnIn: false, to: folder, progress: { _ in })
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }
}
