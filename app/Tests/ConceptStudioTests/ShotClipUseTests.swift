import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

@MainActor struct ShotClipUseTests {
    private struct Fixture {
        var project: ProductionProject
        let scene: PrevisScene
        let clip: ProductionAsset
        let room: ProductionAsset

        func plan(_ use: ShotVideoReference.Use?, text: String = "She crosses the hall.") -> ShotPlan {
            ShotPlan(writtenShot: text, routes: [
                ShotRoute(slug: room.slug, method: .refpack, buildID: "v1"),
                ShotRoute(slug: clip.slug, method: .refpack, buildID: "v1", videoUse: use),
            ], requestedSeconds: 5)
        }

        func issues(_ plan: ShotPlan, frames: Int? = nil) -> [String] {
            var scene = scene
            if let frames { scene.shots[0].frameCount = frames }
            return project.routeIssues(scene: scene, shot: scene.shots[0], plan: plan) { _ in
                throw CancellationError()
            }
        }
    }

    /// A room and a 121-frame walk with its own sound. H3's nearest lengths are 107 frames, which trims the
    /// walk's end, and 124, which holds its last frame.
    private func fixture(at root: URL, packed: Int = 107) throws -> Fixture {
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Hall")
        scene.shots[0].frameCount = ShotPlan.frameCount(seconds: 5)
        var clip = project.newAsset(name: "Walk", role: .motion)
        clip.description = "A slow walk with a turn."
        let room = project.newAsset(name: "Hall", role: .location)
        try project.storeAsset(clip)
        try project.storeAsset(room)
        _ = try writeTestRefPackBuild(in: root, slug: room.slug, name: room.name, role: .location, buildID: "v1")
        var record = try writeTestRefPackBuild(
            in: root, slug: clip.slug, name: clip.name, role: .motion, buildID: "v1", imageCount: 0, includeAudio: true
        )
        try record.receipt.artifacts.append(writeClip(in: record.buildDirectory, slug: clip.slug, frames: packed))
        try JSONEncoder().encode(record.receipt)
            .write(to: record.buildDirectory.appendingPathComponent("receipt.json"))
        return Fixture(project: project, scene: scene, clip: clip, room: room)
    }

    private func writeClip(in folder: URL, slug: String, frames: Int = 107) throws -> ShotsMedia
        .ReferenceAssetArtifact {
        let latents = FrameGrid.videoLatents(for: frames)
        let manifest: JSONValue = .object([
            "format": .string("bexplains.refpack"), "version": .int(1), "name": .string(slug),
            "target": .string("h3_video"), "source_target": .string("h3_video"),
            "encoder_class": .string("minimax_h3.MiniMaxH3VideoVAE"),
            "entries": .array([.object([
                "kind": .string("video"), "latent_key": .string("latent"), "vision_key": .string("vision"),
                "frame_count": .int(frames), "original_resampled_frames": .int(121), "fps": .int(24),
            ])]),
        ])
        let url = folder.appendingPathComponent("refpack/\(slug).safetensors")
        try SafetensorsFile(
            metadata: [ReferenceAssetSafetensors.refPackMetaKey: manifest.pythonDumps()],
            tensors: [
                "latent": .init(
                    dtype: "F32", shape: [1, 24, latents, 2, 2], data: Data(count: 24 * latents * 4 * 4)
                ),
                "vision": .init(dtype: "F32", shape: [9, 2, 2, 3], data: Data(count: 9 * 12 * 4)),
            ]
        ).write(to: url)
        return try .init(
            kind: .refpackVisual, path: "refpack/\(slug).safetensors", entryCount: 1, entryKinds: [.video],
            tokens: latents, sizeBytes: Data(contentsOf: url).count, sha256: RunArtifacts.sha256(of: url)
        )
    }

    private func take(_ f: Fixture, _ plan: ShotPlan, model: ShotPromptModelStub?) async throws -> TakeRecord {
        var writer: ShotPromptWriter.Write?
        if let model {
            writer = { input in try await ShotPromptWriter.write(
                input, using: { .init(client: model) }, waitForDeadline: ShotPromptWriter.neverExpires
            ) }
        }
        return try await f.project.freezeTake(
            scene: f.scene, shot: f.scene.shots[0], plan: plan, catalog: .bundled(), writePrompts: writer,
            adapterFolder: { _ in throw CancellationError() }
        )
    }

    private func written(_ type: String, naming label: String = "<Video 1>") -> [String: String] {
        [
            "subject_definitions": "The model's definitions of \(label).",
            "summary": "[\(type)] The model's summary of \(label).", "retention_analysis": "The model's retention.",
        ]
    }

    /// The same clip in three shots. Only the shot's choice differs, and the asset keeps its description.
    @Test(arguments: [nil, ShotVideoReference.Use.movement, .edit, .continuation])
    func eachUseReachesTheWriter(use: ShotVideoReference.Use?) async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let packed = use == .continuation ? 124 : 107
        let f = try fixture(at: root, packed: packed)
        let saved = try JSONDecoder().decode(ShotPlan.self, from: JSONEncoder().encode(f.plan(use)))
        #expect(saved.routes.last?.videoUse == use)
        #expect(f.issues(saved).isEmpty)
        let isSource = use == .edit || use == .continuation
        let sections = use.map { written($0.rawValue) }
        let model = ShotPromptModelStub(
            ["integrated_multimodal_description: She crosses as in <Video 1>."], sections: isSource ? sections : nil
        )
        let take = try await take(f, saved, model: model)
        let line = try #require(await model.scene?.split(separator: "\n").first { $0.hasPrefix("Clip use (JSON): ") })
        let clips = try JSONDecoder().decode(
            [ShotVideoReference].self, from: Data(line.dropFirst("Clip use (JSON): ".count).utf8)
        )
        let sent = ShotVideoReference(
            label: "<Video 1>", use: use ?? .movement, sourceFrames: 121, sentFrames: packed,
            soundReference: ["<Audio 1>"]
        )
        #expect(clips == [sent])
        #expect(sent.summary.contains(packed == 107 ? "Only 107 of them are sent." : "held for 3 more") && sent.summary
            .contains("<Audio 1>"))

        let message = try #require(await model.scene)
        #expect(message.contains("Reference sections to write:") == isSource)
        // The writer binds the labels itself, so it needs each asset's own description.
        #expect(message.contains(f.clip.description) == isSource)
        if isSource {
            #expect(take.request.referenceSections == sections)
        } else {
            #expect(take.request.referenceSections["subject_definitions"]?.contains(f.clip.description) == true)
        }
        #expect(f.project.assets.first { $0.slug == f.clip.slug } == f.clip)
    }

    @Test func aUseThatCannotBeSentStopsBeforeTheQueue() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var f = try fixture(at: root)
        let short = ShotPlan.frameCount(seconds: 4)
        #expect(f.issues(f.plan(.continuation), frames: short).contains { $0.contains("longer than this take") })
        #expect(f.issues(f.plan(.edit), frames: short).isEmpty)
        // The take is long enough, but the pack lost the clip's last 14 frames when it was built.
        #expect(f.issues(f.plan(.continuation)).contains { $0.contains("left out the clip’s last 14 frames") })

        // A build with only sound has nothing to edit.
        _ = try writeTestRefPackBuild(
            in: root, slug: f.clip.slug, name: f.clip.name, role: .motion, buildID: "v2",
            imageCount: 0, includeAudio: true
        )
        var silent = f.plan(.edit)
        silent.routes[1].buildID = "v2"
        #expect(f.issues(silent).contains { $0.contains("Choose a RefPack with a clip") })

        // Two source clips leave the model no single video to edit.
        let second = f.project.newAsset(name: "Run", role: .video)
        try f.project.storeAsset(second)
        let record = try writeTestRefPackBuild(
            in: root, slug: second.slug, name: second.name, role: .video, buildID: "v1", imageCount: 0
        )
        var receipt = record.receipt
        try receipt.artifacts.append(writeClip(in: record.buildDirectory, slug: second.slug))
        try JSONEncoder().encode(receipt).write(to: record.buildDirectory.appendingPathComponent("receipt.json"))
        var both = f.plan(.edit)
        both.routes.append(ShotRoute(slug: second.slug, method: .refpack, buildID: "v1", videoUse: .continuation))
        #expect(f.issues(both).contains("Edit or continue one clip per shot."))
        both.routes[2].videoUse = .movement
        #expect(f.issues(both).isEmpty)
    }

    /// A summary written by hand is kept. It stops the take only when it contradicts a choice made in the shot.
    @Test func aHandWrittenSummaryIsKeptAndCheckedAgainstTheChoice() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try fixture(at: root)
        func text(_ types: String) -> String {
            """
            subject_definitions: <Video 1> is the walk.

            summary: [\(types)] The target video is an edited version of <Video 1>, at night.

            retention_analysis: Keep the walk.

            detailed_description: She crosses the hall at night.
            """
        }
        let edited = f.plan(.edit, text: text("video editing"))
        #expect(f.issues(edited).isEmpty)
        let context = try f.project.renderContext(scene: f.scene, shot: f.scene.shots[0], plan: edited)
        let request = try edited.request(
            for: f.scene.shots[0], id: UUID(), seed: 1, inputs: [], graph: .bundled(), referenceMap: context.references
        )
        let sections = try #require(request.controls["35.reference_sections"]?.stringValue)
        #expect(sections
            .contains("summary: [video editing] The target video is an edited version of <Video 1>, at night."))

        #expect(f.issues(f.plan(.edit, text: text("reference generation"))).contains { $0.contains("does not say so") })
        #expect(f.issues(f.plan(.movement, text: text("video editing")))
            .contains { $0.contains("no clip in this shot") })
        #expect(f.issues(f.plan(nil, text: text("video editing"))).isEmpty)
    }

    /// The app has no wording of its own for an edit or a continuation.
    @Test func withoutAWriterOrTheDirectorsSectionsNothingIsFrozen() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try fixture(at: root)
        let action = ["integrated_multimodal_description: She crosses."]
        for model in [
            nil, ShotPromptModelStub(nil), ShotPromptModelStub(action),
            ShotPromptModelStub(action, sections: written("reference generation")),
            ShotPromptModelStub(action, sections: written("video editing", naming: "<Video 2>")),
        ] {
            await #expect { try await take(f, f.plan(.edit), model: model) } throws: {
                $0.localizedDescription.contains(ShotPromptWriter.clipFailure)
            }
        }
        #expect(try f.project.takes(sceneID: f.scene.id, shotID: f.scene.shots[0].id).isEmpty)
    }

    /// Two usable clips. The edit is on the second, so a summary about the first is about the wrong one.
    @Test func aSummaryAboutTheOtherClipStopsTheTake() {
        let clips = [
            ShotVideoReference(label: "<Video 1>"), ShotVideoReference(label: "<Video 2>", use: .edit),
        ]
        func problems(_ summary: String) -> [String] {
            ShotPromptCompiler.clipSummaryProblems(summary, clips: clips)
        }
        let types = "[video editing + reference generation]"
        #expect(problems("\(types) An edited version of <Video 1>.")
            == ["The prompt's summary does not name <Video 2>, the clip set to video editing."])
        #expect(problems("\(types) An edited version of <Video 2>, moving like <Video 1>.").isEmpty)
    }
}
