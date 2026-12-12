import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import Testing

struct ShotRefPackWindowTests {
    @MainActor @Test(arguments: [5.0, 15.0])
    func singleBeatBudgetsEveryAttachedRefPack(seconds: Double) async throws {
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
        do {
            let take = try await project.freezeTake(
                scene: scene, shot: shot, plan: plan, catalog: .bundled(),
                adapterFolder: { _ in throw CancellationError() }
            )
            #expect(seconds == 5)
            let window = try #require(take.request.refPackWindows?.first)
            #expect(window.labels == ["<Picture 1>", "<Audio 1>"])
            #expect(window.referenceTokens == 264)
            #expect(window.totalTokens <= window.budgetTokens)
        } catch {
            #expect(seconds == 15)
            #expect(error.localizedDescription.contains("including 264 RefPack tokens"))
            #expect(error.localizedDescription.contains("Ava"))
        }
    }

    @MainActor @Test func freezesShorterWindowsWithTheSameGlobalRefPackLabels() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Hall")
        scene.shots[0].frameCount = ShotPlan.frameCount(seconds: 24)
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
            requestedSeconds: 24
        )
        plan.controls[ShotPlan.megapixels.fieldID] = .double(0.0625)
        var attempts: [Int] = []
        let take = try await project.freezeTake(
            scene: scene, shot: shot, plan: plan, catalog: .bundled(),
            writePrompts: { input in
                attempts.append(input.beatFrames.count)
                #expect(input.message.contains("Bea: <Subject 2>"))
                if input.beatFrames.count == 2 { return ["<Subject 1> crosses.", "<Subject 3> crosses."] }
                return ["<Subject 1> crosses.", "<Subject 2> crosses.", "<Subject 3> crosses."]
            },
            adapterFolder: { _ in throw CancellationError() }
        )
        #expect(attempts == [2, 3])
        #expect(take.request.beats.map(\.text) == [
            "<Subject 1> crosses.", "<Subject 2> crosses.", "<Subject 3> crosses.",
        ])
        #expect(take.request.controls["27.shot_count"] == .int(3))
        #expect(take.request.controls["41.unet_name"] == .string(ShotPlan.referenceCheckpoint))
        let windows = try #require(take.request.refPackWindows)
        let boxesJSON = try #require(take.request.controls["35.shots_json"]?.stringValue)
        let boxes = try #require(JSONSerialization.jsonObject(with: Data(boxesJSON.utf8)) as? [[String: Any]])
        #expect(boxes.compactMap { $0["refpack_labels"] as? [String] } == windows.map(\.beatLabels))
        #expect(windows.map { Set($0.labels) } == [
            ["<Picture 1>", "<Picture 2>", "<Audio 1>"],
            ["<Picture 1>", "<Picture 2>", "<Picture 3>", "<Audio 1>"],
            ["<Picture 2>", "<Picture 3>", "<Audio 1>"],
        ])
        #expect(windows.map(\.referenceTokens) == [520, 776, 520])
        #expect(windows.allSatisfy { $0.totalTokens <= $0.budgetTokens })
        #expect(take.inputs.filter { $0.role == "refpack" }.count == 1)
    }
}
