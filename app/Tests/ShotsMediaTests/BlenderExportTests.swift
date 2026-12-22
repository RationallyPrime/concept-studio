import AVFoundation
import Foundation
import ModelIO
import PrevisCore
@testable import ShotsMedia
import simd
import Testing

/// A shot leaves for Blender and has to look the same there. Apple's USD reader checks the layer on every Mac.
/// Where Blender is installed, the folder is also set up in it and compared through its own camera.
@MainActor
@Suite("A shot for Blender")
struct BlenderExportTests {
    private nonisolated static let blender = "/Applications/Blender.app/Contents/MacOS/Blender"
    private nonisolated static let blenderInstalled = FileManager.default.isExecutableFile(atPath: blender)

    /// A turning, zooming camera past two walkers and a squad, with names USD does not allow.
    private func hardShot() throws -> (scene: PrevisScene, shot: Shot) {
        var scene = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first)
        scene.entities[0].name = "Nóra \"N\" Björk"
        scene.entities[1].name = "2nd walker"
        scene.entities[3].name = "#materials"
        var squad = scene.entities[0]
        squad.id = "squad"
        squad.name = "2nd walker"
        squad.placement.position = Vec3(-3, 0, -4)
        squad.placement.scale = 1.2
        squad.formation = Formation(rows: 2, columns: 3, rowSpacing: 0.9, columnSpacing: 0.8)
        scene.entities.append(squad)
        var first = try #require(scene.shots[0].camera.marks.first)
        first.time = 0
        var second = first
        second.id = "zoom"
        second.time = 0.25
        second.position.x += 0.6
        second.position.y += 0.3
        second.pan += 0.2
        second.tilt -= 0.05
        second.roll = 0.08
        second.focalLength = first.focalLength * 1.7
        scene.shots[0].camera.marks = [first, second]
        scene.shots[0].dialogue = [
            DialogueLine(id: "a", speakerID: scene.entities[0].id, startFrame: 3, text: "Now \\ \"jump\"!\nGo."),
        ]
        return (scene, scene.shots[0])
    }

    /// Where the first and last corner of every part is, for some frames.
    private func corners(_ scene: PrevisScene, _ shot: Shot) throws -> [(frame: SceneFrame, corners: [[Vec3]])] {
        let evaluator = try ShotEvaluator(scene: scene, shotID: shot.id, catalog: .bundled())
        return [0, 3, shot.frameCount - 1].map(evaluator.frame).map { frame in
            (frame, frame.entities.flatMap(\.parts).map { part in
                let points = PartMesh(part.shape).points
                return [points[0], points[points.count - 1]].map(part.transform.transform)
            })
        }
    }

    @Test func appleReadsEveryBodyWhereBlockoutPutsIt() throws {
        let (scene, shot) = try hardShot()
        let evaluator = try ShotEvaluator(scene: scene, shotID: shot.id, catalog: .bundled())
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("shot.usda")
        try ShotUSD.layer(
            BlenderExporter.details(of: shot, in: scene), frames: (0 ..< shot.frameCount).map(evaluator.frame)
        ).write(to: url, atomically: true, encoding: .utf8)
        let asset = MDLAsset(url: url)
        let meshes = try #require(asset.childObjects(of: MDLMesh.self) as? [MDLMesh])
        for (frame, expected) in try corners(scene, shot) {
            // The reader has its own order, so each body part looks for its mesh.
            var found = try meshes.map { mesh in
                let positions = try #require(mesh.vertexAttributeData(forAttributeNamed: MDLVertexAttributePosition))
                let point = positions.dataStart.assumingMemoryBound(to: Float.self)
                let world = MDLTransform.globalTransform(with: mesh, atTime: frame.time)
                let corner = world * SIMD4(point[0], point[1], point[2], 1)
                return SIMD3(corner.x, corner.y, corner.z)
            }
            #expect(found.count == expected.count)
            for corner in expected.map({ $0[0].simd }) {
                let nearest = try #require(found.indices.min {
                    simd_distance(found[$0], corner) < simd_distance(found[$1], corner)
                })
                #expect(simd_distance(found.remove(at: nearest), corner) < 1e-4)
            }
        }
    }

    @Test func partsAreClosedAndFaceOutwards() {
        let size = Vec3(1, 2, 3)
        let shapes: [(PartShape, volume: Double)] = [
            (.box(size: size), 6), (.wedge(size: size), 3), (.cylinder(radius: 1, height: 2), 2 * .pi),
            (.cone(radius: 1, height: 3), .pi), (.sphere(radius: 1), 4 * .pi / 3),
            (.capsule(radius: 1, length: 2), 2 * .pi + 4 * .pi / 3),
        ]
        for (shape, volume) in shapes {
            let mesh = PartMesh(shape)
            let edges = mesh.faces.flatMap { face in face.indices.map { [face[$0], face[($0 + 1) % face.count]] } }
            // Every edge is walked once in each direction.
            #expect(Set(edges).count == edges.count && Set(edges) == Set(edges.map { [$0[1], $0[0]] }), "\(shape)")
            // Positive only when faces point outwards, and close to the smooth shape.
            let measured = mesh.faces.reduce(0.0) { sum, face in
                (1 ..< face.count - 1).reduce(sum) { sum, index in
                    let (a, b, c) = (mesh.points[face[0]], mesh.points[face[index]], mesh.points[face[index + 1]])
                    return sum + (a.x * (b.y * c.z - b.z * c.y) + a.y * (b.z * c.x - b.x * c.z)
                        + a.z * (b.x * c.y - b.y * c.x)) / 6
                }
            }
            #expect(measured > volume * 0.95 && measured < volume * 1.001, "\(shape)")
        }
    }

    @Test(.enabled(if: blenderInstalled && scratchAACAvailable))
    func blenderShowsTheSameShot() async throws {
        var (scene, shot) = try hardShot()
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        shot.scratchAudio = try await ScratchAudioTests.tone(in: folder)
        scene.shots[0] = shot
        let output = try await BlenderExporter(catalog: .bundled()).export(
            scene: scene, shotID: shot.id, options: ExportOptions(passes: [], audioDirectory: folder), to: folder
        )
        let size = shot.canvas.pixelSize
        let expected = try corners(scene, shot).map { frame, parts in
            try [
                "frame": Double(frame.index ?? 0), "lens": frame.camera.focalLength,
                "corners": parts.map { try $0.map { corner -> [Double] in
                    let point = try #require(frame.camera.project(corner, size: size))
                    return [point.x, point.y]
                } },
            ] as [String: Any]
        }
        try JSONSerialization.data(withJSONObject: expected).write(to: folder.appendingPathComponent("expected.json"))
        let check = folder.appendingPathComponent("check.py")
        try Self.check.write(to: check, atomically: true, encoding: .utf8)
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: Self.blender)
        process.arguments = ["-b", "--factory-startup", "-P", check.path, "--", output.path]
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let log = String(bytes: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        process.waitUntilExit()
        #expect(log.contains("SAME SHOT"), "\(log)")
    }

    private static let check = #"""
    import json, runpy, sys
    from pathlib import Path
    import bpy
    from bpy_extras.object_utils import world_to_camera_view

    folder = Path(sys.argv[-1])
    before = set(bpy.data.objects)
    runpy.run_path(str(folder / "set-up-in-blender.py"), run_name="__main__")
    scene = bpy.context.window.scene
    (folder / "guide-audio.m4a").stat()
    next(folder.glob("*.usda")).unlink()  # The keys must not need the file any more.
    assert len(bpy.data.scenes) == 2 and before <= set(bpy.data.objects), "the open file was changed"
    assert [(m.frame, m.name) for m in scene.timeline_markers][0] == (3, 'Nóra "N" Björk: Now \\ "jump"!\nGo.')
    assert [s.type for s in scene.sequence_editor.strips] == ["SOUND"]
    parts = [o for o in scene.objects if o.type == "MESH"]
    width, height = scene.render.resolution_x, scene.render.resolution_y
    worst = 0
    for moment in json.loads((folder.parent.parent / "expected.json").read_text()):
        scene.frame_set(int(moment["frame"]))
        assert abs(scene.camera.data.lens - moment["lens"]) < 1e-3, "lens"
        assert len(parts) == len(moment["corners"])
        seen = []
        for part in parts:
            points = [part.matrix_world @ part.data.vertices[i].co for i in (0, -1)]
            seen.append([world_to_camera_view(scene, scene.camera, p) for p in points])
        left = [[(p.x * width, (1 - p.y) * height) for p in pair] for pair in seen]
        for pair in moment["corners"]:
            nearest = min(left, key=lambda c: sum(abs(a - b) for p, q in zip(c, pair) for a, b in zip(p, q)))
            worst = max(worst, *(abs(a - b) for p, q in zip(nearest, pair) for a, b in zip(p, q)))
            left.remove(nearest)
    assert worst < 0.01, f"{worst} px"
    print("SAME SHOT", worst)
    """#
}
