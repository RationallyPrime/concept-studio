import Foundation
import ImageIO
import PrevisCore
@testable import ShotsMedia
import Testing

/// The 2D passes, drawn without RealityKit, so they run everywhere.
@Suite("pose and layout passes")
@MainActor
struct PassDrawingTests {
    @Test func poseStillsCarryOpenPoseColoursAtTheKeypoints() throws {
        var frame = try smallSampleFrame()
        let person = Self.standingKeypoints()
        frame.entities = [
            EntityFrame(
                id: "ent_person", assetID: "person.man", name: "Man", isActor: true, position: .zero, heading: 0,
                gait: .stand, speed: 0, distanceTravelled: 0, keypoints: person,
                bounds: Box3(min: Vec3(-0.4, 0, -0.2), max: Vec3(0.4, 1.8, 0.2))
            ),
        ]
        let size = frame.canvas.pixelSize
        let pose = try Pixels(PassDrawing.image(size: size) { PassDrawing.drawPose(frame, in: $0) })
        for keypoint in person {
            let pixel = try #require(frame.camera.project(keypoint.position, size: size))
            let (red, green, blue) = PassDrawing.openPoseColors[keypoint.name.rawValue]
            #expect(pose.rgb(Int(pixel.x), Int(pixel.y)) == (red, green, blue), "\(keypoint.name) has the wrong colour")
        }
        // Limbs are drawn at 60 % of their colour: the right thigh is limb 7.
        let hip = try #require(frame.camera.project(Vec3(-0.12, 0.95, 0), size: size))
        let knee = try #require(frame.camera.project(Vec3(-0.13, 0.52, 0), size: size))
        #expect(pose.rgb(Int((hip.x + knee.x) / 2), Int((hip.y + knee.y) / 2)) == (0, 153, 51))
        #expect(pose.rgb(1, 1) == (0, 0, 0))
    }

    @Test func formationPoseSkipsSmallBodiesAndDrawsEachVisibleSkeleton() throws {
        var frame = try smallSampleFrame()
        let size = frame.canvas.pixelSize
        let near = Box3(min: Vec3(-0.4, 0, -0.2), max: Vec3(0.4, 1.8, 0.2))
        let far = Box3(min: Vec3(11.6, 0, -90.2), max: Vec3(12.4, 1.8, -89.8))
        let nose = Vec3(0, 1.62, 0.1)
        let distantNose = Vec3(12, 1.62, -89.9)
        frame.entities = [
            EntityFrame(
                id: "squad", assetID: "person.man", name: "Squad", isActor: true, position: .zero, heading: 0,
                gait: .stand, speed: 0, distanceTravelled: 0, bounds: near,
                formationPoses: [
                    FormationPose(bounds: near, keypoints: [Keypoint(name: .nose, position: nose)]),
                    FormationPose(bounds: far, keypoints: [Keypoint(name: .nose, position: distantNose)]),
                ]
            ),
        ]
        let pose = try Pixels(PassDrawing.image(size: size) { PassDrawing.drawPose(frame, in: $0) })
        let nearPixel = try #require(frame.camera.project(nose, size: size))
        let farPixel = try #require(frame.camera.project(distantNose, size: size))
        #expect(pose.rgb(Int(nearPixel.x), Int(nearPixel.y)) == (255, 0, 0))
        #expect(pose.rgb(Int(farPixel.x), Int(farPixel.y)) == (0, 0, 0))
    }

    @Test func layoutBoxesCoverEachActorInItsColour() throws {
        var frame = try smallSampleFrame()
        let actors = frame.entities.filter(\.isActor)
        try #require(actors.count == 2)
        let labelled = try #require(frame.entities.firstIndex { $0.id == actors[0].id })
        frame.entities[labelled].label = EntityLabel(text: "Hero", color: RGB(hex: "#3366cc"))
        let size = frame.canvas.pixelSize
        let layout = try Pixels(PassDrawing.image(size: size) { PassDrawing.drawLayout(frame, in: $0) })
        func centre(_ entity: EntityFrame) throws -> (Int, Int) {
            let box = try #require(PassDrawing.projectedBounds(entity.bounds, camera: frame.camera, size: size))
            return (Int(box.midX), Int(box.midY))
        }
        let (heroX, heroY) = try centre(frame.entities[labelled])
        #expect(layout.rgb(heroX, heroY) == (0x33, 0x66, 0xCC), "the labelled actor isn't in its label colour")
        let (otherX, otherY) = try centre(actors[1])
        let (red, green, blue) = PassDrawing.layoutPalette[1]
        #expect(
            layout.rgb(otherX, otherY) == (red, green, blue),
            "the second actor isn't in the palette's second colour"
        )
        for prop in frame.entities.filter({ !$0.isActor }) {
            let (x, y) = try centre(prop)
            let covered = try actors.contains { actor in
                try #require(PassDrawing.projectedBounds(actor.bounds, camera: frame.camera, size: size))
                    .contains(CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5))
            }
            if !covered { #expect(layout.rgb(x, y) == (255, 255, 255), "\(prop.name) got a layout box") }
        }
    }

    @Test func namedLayoutBoxDrawsOverItsFormationInItsOriginalPaletteColour() throws {
        var frame = try smallSampleFrame()
        let actors = frame.entities.filter(\.isActor)
        var member = try #require(actors.first), formation = try #require(actors.last)
        member.formationID = formation.id
        member.label = nil
        formation.isFormation = true
        formation.bounds = member.bounds
        formation.keypoints = []
        formation.label = nil
        frame.entities = [member, formation]
        let size = frame.canvas.pixelSize
        let layout = try Pixels(PassDrawing.image(size: size) { PassDrawing.drawLayout(frame, in: $0) })
        let box = try #require(PassDrawing.projectedBounds(member.bounds, camera: frame.camera, size: size))
        #expect(layout.rgb(Int(box.midX), Int(box.midY)) == PassDrawing.layoutPalette[0])
    }

    @Test func everyAnonymousStandInGetsTheSameFaceAsAnIndividual() throws {
        let frame = try smallSampleFrame()
        var group = try #require(frame.entities.first { $0.isActor })
        let points = Self.standingKeypoints()
        let shifted = points.map { Keypoint(
            name: $0.name,
            position: Vec3($0.position.x + 1, $0.position.y, $0.position.z)
        ) }
        let groups = [points, shifted]
        var noses: [Mat4] = [], visors: [Mat4] = []
        for keypoints in groups {
            var member = group
            member.keypoints = keypoints
            let visor = try #require(StandInFace.mark(&member))
            try noses.append(#require(member.parts.last?.transform))
            try visors.append(#require(visor.parts.first?.transform))
        }
        group.keypoints = []
        group.formationPoses = groups.map { FormationPose(bounds: group.bounds, keypoints: $0) }
        let visor = try #require(StandInFace.mark(&group))
        #expect(group.parts.suffix(2).map(\.transform) == noses)
        #expect(visor.parts.map(\.transform) == visors)
        #expect(Set(visor.parts.map(\.id)).count == 2)
        #expect(Set(group.parts.suffix(2).map(\.id)).count == 2)
    }

    /// A person standing at the origin and facing the camera, with the head points spread wider than real
    /// proportions so no joint dot covers another.
    private static func standingKeypoints() -> [Keypoint] {
        let points: [KeypointName: Vec3] = [
            .nose: Vec3(0, 1.62, 0.1), .neck: Vec3(0, 1.45, 0),
            .rightShoulder: Vec3(-0.2, 1.42, 0), .rightElbow: Vec3(-0.3, 1.15, 0), .rightWrist: Vec3(-0.35, 0.9, 0),
            .leftShoulder: Vec3(0.2, 1.42, 0), .leftElbow: Vec3(0.3, 1.15, 0), .leftWrist: Vec3(0.35, 0.9, 0),
            .rightHip: Vec3(-0.12, 0.95, 0), .rightKnee: Vec3(-0.13, 0.52, 0), .rightAnkle: Vec3(-0.13, 0.08, 0),
            .leftHip: Vec3(0.12, 0.95, 0), .leftKnee: Vec3(0.13, 0.52, 0), .leftAnkle: Vec3(0.13, 0.08, 0),
            .rightEye: Vec3(-0.05, 1.68, 0.08), .leftEye: Vec3(0.05, 1.68, 0.08),
            .rightEar: Vec3(-0.11, 1.64, 0), .leftEar: Vec3(0.11, 1.64, 0),
        ]
        return KeypointName.allCases.compactMap { name in
            points[name].map { Keypoint(name: name, position: $0) }
        }
    }
}

/// Naming and geometry that a package depends on, checked without rendering.
@Suite("package names and bounds")
struct PackageNamingTests {
    @Test func entitySlugsNeverCollide() {
        #expect(PackageNames.entitySlugs(["Man", "Man", "Woman"]) == ["man", "man-2", "woman"])
        let slugs = PackageNames.entitySlugs(["Hero", "Hero", "Hero-2"])
        #expect(Set(slugs).count == 3, "two actors share a slug in \(slugs)")
        #expect(Array(slugs.prefix(2)) == ["hero", "hero-2"])
    }

    @Test func theValidatorReportsAPathListedTwice() async throws {
        let package = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: package) }
        try Data("{}".utf8).write(to: package.appendingPathComponent("shot.json"))
        let manifest = PackageManifest(
            format: PackageManifest.formatName, formatVersion: PackageManifest.currentFormatVersion,
            createdBy: "test", shot: ShotRef(id: "shot_1", name: "1A", sceneID: "scene_1", sceneRevision: 0),
            frameRate: 24, frameCount: 22, canvas: ShotCanvas(width: 64, height: 64),
            files: [
                PackageFile(role: .description, path: "shot.json"),
                PackageFile(role: .description, path: "shot.json"),
            ]
        )
        try JSONEncoder().encode(manifest).write(to: package.appendingPathComponent("manifest.json"))
        #expect(await PackageValidator.problems(at: package) == ["shot.json is listed more than once."])
    }

    /// A plate package of the first plate build lists roles and sizes this build never writes. It still reads, so
    /// the validator gets as far as checking its files.
    @Test func aManifestOfTheFirstPlateBuildStillReads() async throws {
        let package = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: package) }
        try Data("{}".utf8).write(to: package.appendingPathComponent("shot.json"))
        try Data("Ada stands frame left.".utf8).write(to: package.appendingPathComponent("legend.txt"))
        let manifest = """
        {"format":"conceptstudio.shot-package","formatVersion":1,"createdBy":"test","frameRate":24,"frameCount":22,
        "shot":{"id":"shot_1","name":"1A","sceneID":"scene_1","sceneRevision":0},
        "canvas":{"width":64,"height":64},"keyCanvas":{"width":128,"height":128},"passes":[],
        "files":[{"role":"description","path":"shot.json"},{"role":"legend","path":"legend.txt"},
        {"role":"plate","path":"plate/c.jpg","plateID":"plate_c","pixelSize":{"width":90,"height":160}}]}
        """
        try Data(manifest.utf8).write(to: package.appendingPathComponent("manifest.json"))
        #expect(await PackageValidator.problems(at: package) == ["plate/c.jpg is listed but missing."])
    }

    /// The validator checks only the passes the manifest lists: layout alone needs no clean video or mattes.
    @Test @MainActor func aLayoutOnlyExportValidatesWithoutTheOtherPasses() async throws {
        let parent = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: parent) }
        let package = try await exportSmallSample(to: parent, options: ExportOptions(passes: [.layout]))
        #expect(await PackageValidator.problems(at: package.url) == [])
        #expect(package.manifest.passes == [.layout])
        let roles = Dictionary(grouping: package.manifest.files, by: \.role).mapValues(\.count)
        // The staging in words and as data goes into every package, whatever its passes.
        #expect(roles == [.guide: 3, .control: 1, .description: 1, .staging: 1, .stagingData: 1])
    }

    @Test(arguments: [
        ["--sample"],
        ["--sample", "--out", "out", "--bogus"],
        ["--sample", "--document", "shots.json", "--out", "out"],
        ["--sample", "--shot", "shot_1", "--out", "out"],
        ["--document", "shots.json", "--out", "out"],
        ["--document", "shots.json", "--shot", "shot_1", "--frames", "22", "--out", "out"],
        ["--blockout", "project.json", "--frames", "23", "--out", "out"],
        ["--blockout", "project.json", "--canvas", "100x100", "--out", "out"],
        ["--blockout", "project.json", "--canvas", "640xabcx1152", "--out", "out"],
        ["--blockout", "project.json", "--passes", "clean,depth", "--out", "out"],
    ])
    @MainActor func aCommandLineItCanNotRunIsAUsageError(_ arguments: [String]) async {
        #expect(await ShotsCommandLine.run(arguments: arguments) == 2)
    }

    /// Camera at the origin looking down −Z with a 90° vertical field of view: a box from depth 1 to behind the
    /// camera shows its far side at x = 352 and reaches past the canvas's right, top and bottom edges at the near
    /// plane.
    @Test func boundsThatCrossTheCameraPlaneCoverWhatTheyShow() throws {
        let camera = CameraFrame(position: .zero, pan: 0, tilt: 0, roll: 0, focalLength: 12, verticalFOV: .pi / 2)
        let bounds = Box3(min: Vec3(0.1, -0.1, -1), max: Vec3(0.2, 0.1, 1))
        let box = try #require(PassDrawing.projectedBounds(
            bounds,
            camera: camera,
            size: PixelSize(width: 640, height: 640)
        ))
        #expect(abs(box.minX - 352) < 0.5)
        #expect(box.maxX == 640 && box.minY == 0 && box.maxY == 640, "the box was cut to \(box)")
    }
}

@Suite("shot packages", .enabled(if: renderingEnabled))
@MainActor
struct PackageTests {
    @Test func eachMatteIsWhiteOnlyOverItsActor() async throws {
        let frame = try smallSampleFrame()
        let scene = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first)
        let size = frame.canvas.pixelSize
        let renderer = try ShotFrameRenderer()
        let actors = frame.entities.filter(\.isActor)
        try #require(actors.count == 2)
        for actor in actors {
            let buffer = try renderer.pixelBuffer(size)
            try await renderer.render(frame, look: PrevisLook(scene: scene), matte: actor.id, into: buffer)
            let matte = try Pixels(ShotFrameRenderer.image(from: buffer))
            let box = try #require(PassDrawing.projectedBounds(actor.bounds, camera: frame.camera, size: size))
                .insetBy(dx: -1, dy: -1)
            var inside = 0, outside = 0, grey = 0
            for y in 0 ..< matte.height {
                for x in 0 ..< matte.width {
                    let pixel = matte.rgb(x, y)
                    guard pixel != (0, 0, 0) else { continue }
                    guard pixel == (255, 255, 255) else {
                        grey += 1
                        continue
                    }
                    if box.contains(CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)) {
                        inside += 1
                    } else {
                        outside += 1
                    }
                }
            }
            #expect(grey == 0, "\(actor.name)'s matte has \(grey) pixels that are neither black nor white")
            #expect(outside == 0, "\(actor.name)'s matte is white outside the actor")
            #expect(inside > 100, "\(actor.name)'s matte is nearly empty")
        }
    }

    @Test func formationMatteIncludesTheNamedMemberUntilDeparture() async throws {
        var frame = try smallSampleFrame()
        let actors = frame.entities.indices.filter { frame.entities[$0].isActor }
        try #require(actors.count == 2)
        let formation = frame.entities[actors[0]].id, member = actors[1]
        let renderer = try ShotFrameRenderer()
        let buffer = try renderer.pixelBuffer(frame.canvas.pixelSize)
        func matte(_ frame: SceneFrame, _ id: EntityID) async throws -> Pixels {
            try await renderer.render(frame, look: PrevisLook(lighting: .day), matte: id, into: buffer)
            return try Pixels(ShotFrameRenderer.image(from: buffer))
        }
        frame.entities[member].formationID = formation
        let together = try await matte(frame, formation)
        frame.entities[member].formationID = nil
        let departed = try await matte(frame, formation)
        let individual = try await matte(frame, frame.entities[member].id)
        var memberPixels = 0, wrong = 0
        for y in 0 ..< together.height {
            for x in 0 ..< together.width {
                let named = individual.rgb(x, y).0, group = departed.rgb(x, y).0
                if named == 255 { memberPixels += 1 }
                if named + group != together.rgb(x, y).0 { wrong += 1 }
            }
        }
        #expect(memberPixels > 100)
        #expect(wrong == 0)
    }

    /// IT1, the suite's one full-length export, through the command line.
    @Test func theFullSampleExportsAValidPackage() async throws {
        let out = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: out) }
        #expect(await ShotsCommandLine.run(arguments: ["--sample", "--out", out.path]) == 0)
        let package = try onlyPackage(in: out)
        #expect(await PackageValidator.problems(at: package) == [])
        let manifest = try JSONDecoder().decode(
            PackageManifest.self, from: Data(contentsOf: package.appendingPathComponent("manifest.json"))
        )
        #expect(manifest.frameCount == 124 && manifest.canvas == ShotCanvas(width: 640, height: 1152))
        #expect(manifest.passes == PassKind.allCases)
        let roles = Dictionary(grouping: manifest.files, by: \.role).mapValues(\.count)
        // 3 guide frames × clean, pose, layout; pose and layout videos; the clean video; two actors' mattes with a
        // still at each guide frame; shot.json.
        #expect(roles == [
            .guide: 9,
            .control: 2,
            .reference: 1,
            .matte: 8,
            .description: 1,
            .staging: 1,
            .stagingData: 1,
        ])
        let videos = manifest.files.filter { $0.path.hasSuffix(".mp4") }
        #expect(videos.count == 5 && videos.allSatisfy { $0.frameCount == 124 }, "video entries: \(videos)")
        try Self.expectPoseKeypoints(in: package, manifest: manifest)
    }

    /// Every keypoint in a pose guide still carries its OpenPose colour at the pixel `CameraFrame.project` gives,
    /// unless it falls off the canvas or a dot drawn after it covers it.
    private static func expectPoseKeypoints(in package: URL, manifest: PackageManifest) throws {
        let scene = try #require(ShotsSamples.twoPersonWalk().scenes.first)
        let evaluator = try ShotEvaluator(scene: scene, shotID: manifest.shot.id, catalog: ContentCatalog.bundled())
        let size = manifest.canvas.pixelSize, radius = max(1, Double(size.width) / 160)
        var checked = 0
        for guide in manifest.files where guide.role == .guide && guide.variant == .pose {
            let frame = try evaluator.frame(#require(guide.frame))
            let pose = try bgraPixels(of: package.appendingPathComponent(guide.path))
            // Dots in drawing order: each person's keypoints in COCO order, people in entity order.
            let dots = frame.entities.flatMap { entity in
                entity.keypoints.sorted { $0.name.rawValue < $1.name.rawValue }.compactMap { keypoint in
                    frame.camera.project(keypoint.position, size: size).map { (keypoint.name, $0) }
                }
            }
            for (index, (name, pixel)) in dots.enumerated() {
                let onCanvas = pixel.x >= 0 && pixel.y >= 0 && pixel.x < Double(size.width) && pixel
                    .y < Double(size.height)
                let covered = dots[(index + 1)...]
                    .contains { hypot($0.1.x - pixel.x, $0.1.y - pixel.y) <= radius + 1.5 }
                guard onCanvas, !covered else { continue }
                let (red, green, blue) = PassDrawing.openPoseColors[name.rawValue]
                #expect(pose.rgb(Int(pixel.x), Int(pixel.y)) == (red, green, blue), "\(name) in \(guide.path)")
                checked += 1
            }
        }
        #expect(checked >= 18, "only \(checked) keypoints could be checked")
    }

    /// A PNG redrawn into the renderer's BGRA layout, so `Pixels` reads its channels the same way.
    private static func bgraPixels(of url: URL) throws -> Pixels {
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let context = try #require(CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return try Pixels(#require(context.makeImage()))
    }

    /// The small sample through `--document`, then one file deleted from the valid package.
    @Test func aDocumentExportValidatesUntilAFileGoesMissing() async throws {
        let parent = try scratchFolder(), input = try scratchFolder()
        defer {
            try? FileManager.default.removeItem(at: parent)
            try? FileManager.default.removeItem(at: input)
        }
        var document = ShotsSamples.twoPersonWalk(small: true)
        let shot = try #require(document.scenes.first?.shots.first)
        let facts = try ShotPromptCompiler.facts(
            scene: document.scenes[0],
            shotID: shot.id,
            catalog: ContentCatalog.bundled()
        )
        let prompt = ShotPromptCompiler.assemble(
            facts, sections: ["[Shot 1] The man walks toward the woman.", "Footsteps.", "N/A"], writtenBy: "test-model"
        )
        document.scenes[0].shots[0].prompt = prompt
        // The blocking changed after the prompt was written, so the package says the prompt is stale.
        document.scenes[0].revision += 1
        let path = input.appendingPathComponent("shots.json")
        try JSONEncoder().encode(document).write(to: path)
        let arguments = ["--document", path.path, "--shot", shot.id, "--out", parent.path]
        #expect(await ShotsCommandLine.run(arguments: arguments) == 0)
        let package = try onlyPackage(in: parent)
        #expect(await PackageValidator.problems(at: package) == [])
        // A shot with a prompt carries it exactly as stored, with its sections and facts beside it.
        #expect(try String(contentsOf: package.appendingPathComponent("prompt.txt"), encoding: .utf8) == prompt.text)
        let manifest = try JSONDecoder().decode(
            PackageManifest.self, from: Data(contentsOf: package.appendingPathComponent("manifest.json"))
        )
        #expect(manifest.files.filter { $0.role == .prompt || $0.role == .promptSections }.map(\.path)
            == ["prompt.txt", "prompt.json"])
        let promptFile = try #require(JSONSerialization.jsonObject(
            with: Data(contentsOf: package.appendingPathComponent("prompt.json"))
        ) as? [String: Any])
        #expect(promptFile["sceneRevision"] as? Int == 0)
        #expect((promptFile["problems"] as? [String])?.map { $0.contains("now at revision 1") } == [true])
        try FileManager.default.removeItem(at: package.appendingPathComponent("control/layout.mp4"))
        #expect(await PackageValidator.problems(at: package) == ["control/layout.mp4 is listed but missing."])
    }

    /// IT2: Blockout's project format through the import and the exporter, then the same through the command line,
    /// both at 22 frames and 320 × 576.
    @Test func aBlockoutProjectExportsThroughTheImportAndTheCommandLine() async throws {
        let parent = try scratchFolder(), input = try scratchFolder()
        defer {
            try? FileManager.default.removeItem(at: parent)
            try? FileManager.default.removeItem(at: input)
        }
        let project = input.appendingPathComponent("project.json")
        try ShotsSamples.blockoutProjectJSON().write(to: project)
        let catalog = try ContentCatalog.bundled()
        let imported = try BlockoutImport.document(fromProjectJSON: Data(contentsOf: project), catalog: catalog)
        var scene = try #require(imported.0.scenes.first)
        scene.shots[0].frameCount = 22
        scene.shots[0].canvas = ShotCanvas(width: 320, height: 576)
        scene.shots[0].guideFrames = scene.shots[0].guideFrames.filter { $0 > 0 && $0 < 21 }
        let direct = try await ShotExporter(catalog: catalog).export(
            scene: scene, shotID: scene.shots[0].id, options: .standard,
            to: FolderDestination(parent: parent.appendingPathComponent("direct")), progress: { _ in }
        )
        #expect(await PackageValidator.problems(at: direct.url) == [])
        let out = parent.appendingPathComponent("command-line")
        let arguments = ["--blockout", project.path, "--frames", "22", "--canvas", "320x576", "--out", out.path]
        #expect(await ShotsCommandLine.run(arguments: arguments) == 0)
        let package = try onlyPackage(in: out)
        #expect(await PackageValidator.problems(at: package) == [])
        let manifest = try JSONDecoder().decode(
            PackageManifest.self, from: Data(contentsOf: package.appendingPathComponent("manifest.json"))
        )
        for written in [direct.manifest, manifest] {
            #expect(written.frameCount == 22 && written.canvas == ShotCanvas(width: 320, height: 576))
            #expect(written.passes == PassKind.allCases)
        }
    }

    /// `--shot` by name refuses a name two shots share instead of exporting the first of them.
    @Test func aShotNameTwoShotsShareIsRefused() async throws {
        let parent = try scratchFolder(), input = try scratchFolder()
        defer {
            try? FileManager.default.removeItem(at: parent)
            try? FileManager.default.removeItem(at: input)
        }
        var project = try #require(
            JSONSerialization.jsonObject(with: ShotsSamples.blockoutProjectJSON()) as? [String: Any]
        )
        var scenes = try #require(project["scenes"] as? [[String: Any]])
        var shots = try #require(scenes[0]["shots"] as? [[String: Any]])
        var twin = shots[0]
        twin["id"] = "shot-twin"
        shots.append(twin)
        scenes[0]["shots"] = shots
        project["scenes"] = scenes
        let path = input.appendingPathComponent("project.json")
        try JSONSerialization.data(withJSONObject: project).write(to: path)
        let name = try #require(twin["name"] as? String)
        let byName = ["--blockout", path.path, "--shot", name, "--out", parent.path]
        #expect(await ShotsCommandLine.run(arguments: byName) == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path) == [])
        // By id it exports, and `--passes clean` validates with the clean pass alone.
        let byID = ["--blockout", path.path, "--shot", "shot-twin", "--frames", "5", "--passes", "clean"]
        #expect(await ShotsCommandLine.run(arguments: byID + ["--out", parent.path]) == 0)
        let package = try onlyPackage(in: parent)
        #expect(await PackageValidator.problems(at: package) == [])
        let manifest = try writtenManifest(package)
        #expect(manifest.shot.id == "shot-twin" && manifest.frameCount == 5 && manifest.passes == [.clean])
    }

    /// Without `--scene` and `--shot` the first scene's first shot exports, as Blockout opens a project
    /// (`src/renderer/store.ts:233-239`). `--scene` takes a scene's id or its index from 0.
    @Test func theFirstSceneAndShotExportUnlessOthersAreNamed() async throws {
        let parent = try scratchFolder(), input = try scratchFolder()
        defer {
            try? FileManager.default.removeItem(at: parent)
            try? FileManager.default.removeItem(at: input)
        }
        var project = try #require(
            JSONSerialization.jsonObject(with: ShotsSamples.blockoutProjectJSON()) as? [String: Any]
        )
        var scenes = try #require(project["scenes"] as? [[String: Any]])
        var shots = try #require(scenes[0]["shots"] as? [[String: Any]])
        var second = shots[0]
        second["id"] = "shot-1b"
        shots.append(second)
        scenes[0]["shots"] = shots
        var other = scenes[0]
        other["id"] = "scene-2"
        other["number"] = 2
        other["shots"] = try shots.map { shot in
            var copy = shot
            copy["id"] = try "scene-2-" + #require(shot["id"] as? String)
            return copy
        }
        scenes.append(other)
        project["scenes"] = scenes
        let path = input.appendingPathComponent("project.json")
        try JSONSerialization.data(withJSONObject: project).write(to: path)
        let runs: [([String], String, String)] = [
            ([], "shot-1", "scene-1"),
            (["--scene", "1"], "scene-2-shot-1", "scene-2"),
            (["--scene", "scene-2", "--shot", "scene-2-shot-1b"], "scene-2-shot-1b", "scene-2"),
        ]
        for (index, (options, shotID, sceneID)) in runs.enumerated() {
            let out = parent.appendingPathComponent("run-\(index)")
            let arguments = ["--blockout", path.path, "--frames", "5", "--passes", "layout"] + options
            #expect(await ShotsCommandLine.run(arguments: arguments + ["--out", out.path]) == 0)
            let manifest = try writtenManifest(onlyPackage(in: out))
            #expect(manifest.shot.id == shotID && manifest.shot.sceneID == sceneID, "\(options)")
        }
    }

    @Test func theValidatorNamesAVideoListedWithoutTheFrameCount() async throws {
        let parent = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: parent) }
        let exported = try await exportSmallSample(to: parent)
        var manifest = exported.manifest
        let index = try #require(manifest.files.firstIndex { $0.path == "control/pose.mp4" })
        manifest.files[index].frameCount = nil
        try JSONEncoder().encode(manifest).write(to: exported.url.appendingPathComponent("manifest.json"))
        #expect(await PackageValidator.problems(at: exported.url) == [
            "control/pose.mp4 is listed without the package's frame count \(manifest.frameCount).",
        ])
    }

    @Test func aCancelledExportLeavesNothingBehind() async throws {
        let parent = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: parent) }
        let box = ExportTaskBox()
        box.task = Task {
            try await exportSmallSample(to: parent) { _ in
                if let task = box.task, !task.isCancelled { Task { task.cancel() } }
            }
        }
        let task = try #require(box.task)
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path) == [])
    }
}

@MainActor func exportSmallSample(
    to parent: URL,
    options: ExportOptions = .standard,
    progress: @escaping @MainActor (ExportProgress) -> Void = { _ in }
) async throws -> ExportedPackage {
    let scene = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first)
    let shot = try #require(scene.shots.first)
    return try await ShotExporter(catalog: ContentCatalog.bundled()).export(
        scene: scene, shotID: shot.id, options: options, to: FolderDestination(parent: parent), progress: progress
    )
}

/// The one package a FolderDestination wrote under `out`.
private func onlyPackage(in out: URL) throws -> URL {
    let manager = FileManager.default
    let shots = try manager.contentsOfDirectory(at: out, includingPropertiesForKeys: nil)
    try #require(shots.count == 1)
    let packages = try manager.contentsOfDirectory(at: shots[0], includingPropertiesForKeys: nil)
    try #require(packages.count == 1)
    return packages[0]
}

private func writtenManifest(_ package: URL) throws -> PackageManifest {
    try JSONDecoder().decode(
        PackageManifest.self, from: Data(contentsOf: package.appendingPathComponent("manifest.json"))
    )
}

@MainActor final class ExportTaskBox {
    var task: Task<ExportedPackage, any Error>?
}

@MainActor private func smallSampleFrame() throws -> SceneFrame {
    let scene = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first)
    let shot = try #require(scene.shots.first)
    return try ShotEvaluator(scene: scene, shotID: shot.id, catalog: ContentCatalog.bundled())
        .frame(shot.guideFrames.first ?? 0)
}
