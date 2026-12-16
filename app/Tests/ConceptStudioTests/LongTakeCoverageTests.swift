import AppKit
import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import SwiftUI
import Testing

struct LongTakeCoverageTests {
    private let prompts = ["<Subject 1> crosses.", "<Subject 2> crosses.", "<Subject 3> crosses."]

    /// A 36 s take with three people, which the H3 plan splits into three windows.
    private func hall(at root: URL) throws -> (project: ProductionProject, scene: PrevisScene, plan: ShotPlan) {
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Hall")
        scene.shots[0].frameCount = ShotPlan.frameCount(seconds: 36)
        scene.shots[0].canvas = ShotCanvas(width: 256, height: 256)
        var plan = ShotPlan(writtenShot: "Ava, Bea and Cora cross the hall in turn.", requestedSeconds: 36)
        for (index, name) in ["Ava", "Bea", "Cora"].enumerated() {
            let asset = project.newAsset(name: name, role: .character)
            try project.storeAsset(asset)
            _ = try writeTestRefPackBuild(
                in: root, slug: asset.slug, name: name, role: .character,
                buildID: "v1", includeAudio: index == 1, seedByte: UInt8(index + 1), latentEdge: 32
            )
            plan.routes.append(ShotRoute(slug: asset.slug, method: .refpack, buildID: "v1"))
        }
        plan.controls[ShotPlan.megapixels.fieldID] = .double(0.0625)
        return (project, scene, plan)
    }

    @MainActor @Test func shiftedCuesReachTheWriterCoverageAndFrozenBeats() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (project, scene, original) = try hall(at: root)
        let shot = scene.shots[0]
        var plan = original
        plan.h3BeatStarts = [270, 601]
        plan.controls["27.frozen_steps"] = .int(-1)
        try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
        let saved = try project.plan(sceneID: scene.id, shot: shot)
        let before = try #require(try LongTakeCoverage.of(
            shot, in: scene, plan: saved, takes: [], project: project
        ))
        #expect(before.windows.map(\.beat) == [0 ... 269, 270 ... 600, 601 ... 871])
        let written = prompts
        let take = try await project.freezeTake(
            scene: scene, shot: shot, plan: saved, catalog: .bundled(),
            writePrompts: { input in
                #expect(input.beatFrames == [270, 331, 271])
                #expect(input.handOverSeconds > ShotPlan.windowOverlap)
                return .init(prompts: written)
            }, adapterFolder: { _ in throw CancellationError() }
        )
        #expect(take.request.beats.map(\.frameCount) == [270, 331, 271])
        #expect(take.request.controls["27.frozen_steps"]?.intValue == -1)
        let json = try #require(take.request.controls["35.shots_json"]?.stringValue)
        let rows = try #require(try JSONValue(parsing: Data(json.utf8)).arrayValue)
        #expect(rows.compactMap { $0.objectValue?["seconds"]?.doubleValue } == [270, 331, 271].map { Double($0) / 24 })
        for starts in [[1, 2], [290, 290], [Int.min, Int.max], [291]] {
            plan.h3BeatStarts = starts
            #expect(throws: StudioError.self) { try plan.promptTiming(for: shot) }
            let issues = project.shotRequirements(
                scene: scene, shot: shot, plan: plan, edit: SceneEdit(),
                adapterFolder: { _ in throw CancellationError() }
            )
            #expect(!issues.setup.isEmpty)
        }
    }

    @MainActor @Test func invalidBeatStartsCanBeResetEvenAfterTurningAdvancedOff() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (_, scene, original) = try hall(at: root)
        var plan = original
        plan.h3BeatStarts = [290]
        let controls = ShotControls(content: ShotBeatTiming(
            shot: scene.shots[0], plan: Binding(get: { plan }, set: { plan = $0 }), advanced: false
        ))
        defer { controls.close() }
        try await controls.press("Restore even spacing")
        #expect(plan.h3BeatStarts == nil)
        #expect(try plan.promptTiming(for: scene.shots[0]).beatFrames == [290, 291, 291])
    }

    @MainActor @Test func previewMatchesTheFrozenTake() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var (project, scene, plan) = try hall(at: root)
        var shot = scene.shots[0]
        func coverage(_ takes: [TakeRecord]) throws -> LongTakeCoverage {
            try #require(try LongTakeCoverage.of(shot, in: scene, plan: plan, takes: takes, project: project))
        }

        let before = try coverage([])
        #expect(before.writtenBy == nil && before.windows.allSatisfy { $0.written == nil })
        #expect(before.windows.map(\.overlaps) == [[1], [0, 2], [1]])
        #expect(before.windows.map(\.beat) == [0 ... 289, 290 ... 580, 581 ... 871])
        #expect(before.windows[0].reach.lowerBound == 0 && before.windows[2].reach.upperBound == 871)

        let written = prompts
        let take = try await project.freezeTake(
            scene: scene, shot: shot, plan: plan, catalog: .bundled(),
            writePrompts: { _ in .init(prompts: written) }, adapterFolder: { _ in throw CancellationError() }
        )
        let frozen = try #require(take.request.refPackWindows)
        let after = try coverage([take])
        #expect(after.writtenBy == take.id)
        #expect(after.windows.map(\.written) == frozen)
        #expect(after.windows.map(\.beat.count) == take.request.beats.map(\.frameCount))
        let middle = after.lines(for: after.windows[1])
        #expect(middle.contains("References: Bea <Picture 2> <Audio 1>"))
        #expect(middle.contains("From overlapping windows: Ava <Picture 1>, Cora <Picture 3>"))
        // The figures shown before the beats are written must hold for the take that follows.
        #expect(before.windows.map(\.targetTokens) == frozen.map(\.targetTokens))
        #expect(frozen.allSatisfy { $0.referenceTokens <= before.referenceLimit })

        // A new name changes no window. New words or a different cast do.
        shot.name = "Renamed"
        scene.shots[0].name = "Renamed"
        plan.runName = "Another run"
        #expect(try coverage([take]).writtenBy == take.id)
        let original = plan
        plan.writtenShot = "Cora crosses alone."
        #expect(try coverage([take]).writtenBy == nil)
        plan = original
        plan.routes.removeLast()
        #expect(try coverage([take]).writtenBy == nil)
    }

    /// The plan can stay the same while the people behind it change.
    @MainActor @Test func aDifferentCastOrPackIsNotTheSameTake() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var (project, scene, plan) = try hall(at: root)
        // Ava's route follows her latest build.
        plan.routes[0].buildID = nil
        scene.entities = ["one", "two"].map {
            PrevisEntity(
                id: EntityID($0), assetID: "person.man", name: $0,
                placement: Placement(position: .init(0, 0, 0), heading: 0, scale: 1)
            )
        }
        scene.entities[0].referenceAssetSlug = plan.routes[0].slug
        let written = prompts
        let take = try await project.freezeTake(
            scene: scene, shot: scene.shots[0], plan: plan, catalog: .bundled(),
            writePrompts: { _ in .init(prompts: written) }, adapterFolder: { _ in throw CancellationError() }
        )
        func isCurrent(_ scene: PrevisScene, _ project: ProductionProject) throws -> Bool {
            try LongTakeCoverage.of(
                scene.shots[0], in: scene, plan: plan, takes: [take], project: project
            )?.writtenBy == take.id
        }
        #expect(try isCurrent(scene, project))

        var swapped = scene
        swapped.entities[0].referenceAssetSlug = nil
        swapped.entities[1].referenceAssetSlug = plan.routes[0].slug
        #expect(try !isCurrent(swapped, project))

        var described = project
        var ava = try #require(described.assets.first { $0.slug == plan.routes[0].slug })
        ava.description = "Short red hair."
        try described.storeAsset(ava)
        #expect(try !isCurrent(scene, described))
        ava.description = ""
        try described.storeAsset(ava)
        #expect(try isCurrent(scene, described))

        _ = try writeTestRefPackBuild(
            in: root, slug: ava.slug, name: ava.name, role: .character,
            buildID: "v2", includeAudio: false, seedByte: 9, latentEdge: 32
        )
        #expect(try project.refPackBuilds(slug: ava.slug).count == 2)
        #expect(try !isCurrent(scene, project))
    }

    @MainActor @Test func showsWhereKeysAndTheGuideReach() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var (project, scene, plan) = try hall(at: root)
        plan.setSource(.blockout, for: .first)
        plan.setSource(.blockout, for: .last)
        plan.branches.insert(.controlVideo)
        scene.entities = []
        for index in scene.blocking.indices {
            scene.blocking[index].tracks = []
        }
        var shot = scene.shots[0]
        let coverage = try #require(
            try LongTakeCoverage.of(shot, in: scene, plan: plan, takes: [], project: project)
        )
        #expect(coverage.windows.map(\.keys) == [[.first], [], [.last]])
        #expect(coverage.follow == (shot.hasBlocking(in: scene) ? .everyFrame : .nothingToFollow))

        // One window needs no preview, and LTX has none.
        shot.frameCount = ShotPlan.frameCount(seconds: 5)
        plan.requestedSeconds = 5
        #expect(try LongTakeCoverage.of(shot, in: scene, plan: plan, takes: [], project: project) == nil)
        shot.setRenderModel(.ltx25)
        #expect(try LongTakeCoverage.of(shot, in: scene, plan: plan, takes: [], project: project) == nil)
    }
}
