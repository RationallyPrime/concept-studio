import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import Testing

struct ShotRefPackWindowTests {
    @MainActor @Test(arguments: [5.0, 15.0])
    func singleBeatCarriesEveryAttachedRefPackAtAnyLength(seconds: Double) async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Hall")
        scene.shots[0].frameCount = ShotPlan.frameCount(seconds: seconds)
        let asset = project.newAsset(name: "Ava", role: .character)
        try project.storeAsset(asset)
        _ = try writeTestRefPackBuild(
            in: root, slug: asset.slug, name: asset.name, role: .character,
            buildID: "v1", includeAudio: true, latentEdge: 32
        )
        let shot = scene.shots[0]
        var plan = ShotPlan(
            writtenShot: "Someone crosses the hall.",
            routes: [ShotRoute(slug: asset.slug, method: .refpack, buildID: "v1")],
            requestedSeconds: seconds
        )
        plan.controls[ShotPlan.megapixels.fieldID] = .double(0.0625)
        var labelled = false
        let take = try await project.freezeTake(
            scene: scene, shot: shot, plan: plan, catalog: .bundled(),
            writePrompts: { input in
                // Without its labels the writer invents the subject and the text overrides the reference.
                labelled = input.message.contains("Ava: <Subject 1>")
                return ["integrated_multimodal_description: <Subject 1> crosses the hall."]
            },
            adapterFolder: { _ in throw CancellationError() }
        )
        #expect(labelled)
        let window = try #require(take.request.refPackWindows?.first)
        #expect(window.labels == ["<Picture 1>", "<Audio 1>"])
        #expect(window.referenceTokens == 264)
    }

    private func examples() throws -> WindowFixture {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("tests/fixtures/h3-windows.json")
        return try JSONDecoder().decode(WindowFixture.self, from: Data(contentsOf: url))
    }

    @Test func workerAndEditorShareWindowPlans() throws {
        let fixture = try examples()
        #expect(FrameGrid.fps == fixture.fps)
        #expect(ShotRecipe.clipLimit == Double(fixture.capSeconds))
        #expect(ShotPlan.windowOverlap == Double(fixture.overlapSeconds))
        for row in fixture.cases {
            var shot = PrevisScene.make(
                id: "scene", name: "Hall", takeID: "walk", shotID: "wide", cameraMarkID: "camera"
            ).shots[0]
            shot.frameCount = ShotPlan.frameCount(seconds: row.seconds)
            var plan = ShotPlan(requestedSeconds: row.seconds)
            plan.h3BeatStarts = row.cueFrames
            let timing = try plan.promptTiming(for: shot)
            #expect(shot.frameCount == row.frames)
            #expect(FrameGrid.videoLatents(for: shot.frameCount) == row.latents)
            #expect(timing.beatFrames == row.beatFrames)
            #expect(timing.windowLatents == row.windowLatents)
            let cuts = ShotPlan.latentCuts(for: timing.beatFrames, latents: row.latents)
            #expect(cuts.map(FrameGrid.decodedFrame) == row.frameCuts)
            #expect(ShotPlan.windowStarts(timing, stagger: row.stagger).first == row.starts)
            #expect((timing.beatFrames.count > 1 ? ShotPlan.windowOverlapLatents : 0) == row.overlapLatents)
        }
    }

    @MainActor @Test func freezesEachWindowWithItsOwnRefPackLabels() async throws {
        let row = try #require(try examples().cases.first { $0.windows != nil })
        let prompts = try #require(row.prompts)
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Hall")
        scene.shots[0].frameCount = ShotPlan.frameCount(seconds: row.seconds)
        scene.shots[0].canvas = ShotCanvas(width: 256, height: 256)
        let shot = scene.shots[0]
        let names = ["Ava", "Bea", "Cora"]
        var routes: [ShotRoute] = []
        for (index, name) in names.enumerated() {
            let asset = project.newAsset(name: name, role: .character)
            try project.storeAsset(asset)
            _ = try writeTestRefPackBuild(
                in: root, slug: asset.slug, name: name, role: .character,
                buildID: "v1", includeAudio: index == 1, seedByte: UInt8(index + 1), latentEdge: 32
            )
            routes.append(ShotRoute(slug: asset.slug, method: .refpack, buildID: "v1"))
        }
        var plan = ShotPlan(
            writtenShot: "Ava, Bea and Cora cross the hall in turn.",
            routes: routes,
            requestedSeconds: row.seconds
        )
        plan.controls[ShotPlan.megapixels.fieldID] = .double(0.0625)
        var attempts: [Int] = []
        let take = try await project.freezeTake(
            scene: scene, shot: shot, plan: plan, catalog: .bundled(),
            writePrompts: { input in
                attempts.append(input.beatFrames.count)
                #expect(input.message.contains("Bea: <Subject 2>"))
                return .init(prompts: prompts)
            },
            adapterFolder: { _ in throw CancellationError() }
        )
        #expect(attempts == [3])
        #expect(take.request.beats.map(\.text) == prompts)
        #expect(take.request.controls["27.shot_count"] == .int(3))
        #expect(take.request.controls["41.unet_name"] == .string(ShotPlan.referenceCheckpoint))
        let windows = try #require(take.request.refPackWindows)
        let boxesJSON = try #require(take.request.controls["35.shots_json"]?.stringValue)
        let boxes = try #require(JSONSerialization.jsonObject(with: Data(boxesJSON.utf8)) as? [[String: Any]])
        #expect(boxes.compactMap { $0["refpack_labels"] as? [String] } == windows.map(\.beatLabels))
        #expect(windows == row.windows)
        #expect(take.inputs.filter { $0.role == "refpack" }.count == 1)
    }
}

private struct WindowFixture: Decodable {
    let fps, capSeconds, overlapSeconds: Int
    let cases: [Example]
    struct Example: Decodable {
        let seconds: Double
        let frames, latents, windowLatents, overlapLatents: Int
        let beatFrames, frameCuts, starts: [Int]
        let cueFrames: [Int]?
        let stagger: Bool
        let prompts: [String]?
        let windows: [TakeRefPackWindow]?
    }
}
