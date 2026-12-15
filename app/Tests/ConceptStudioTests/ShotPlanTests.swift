import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

@Suite("Production shot plans and immutable requests")
struct ShotPlanTests {
    private func shot(seconds: Double) -> Shot {
        var shot = PrevisScene.make(
            id: "scene",
            name: "Test",
            takeID: "block",
            shotID: "shot",
            cameraMarkID: "camera"
        ).shots[0]
        shot.frameCount = ShotPlan.frameCount(seconds: seconds)
        shot.prompt = ShotPrompt(text: "The light moves slowly.", sceneRevision: 0, writtenBy: "test")
        return shot
    }

    @Test(arguments: [14.99, 15.0, 15.01, 24, 40, 60])
    func durationSelectsRecipeBeforeSnapAndCompilesOneContinuousTake(seconds: Double) throws {
        let shot = shot(seconds: seconds), graph = try ShotPlan.graph()
        var plan = ShotPlan()
        plan.requestedSeconds = seconds
        let clip = seconds <= 15
        let prompts = clip ? nil : try plan.promptTiming(for: shot).beatFrames.indices.map { "Beat \($0 + 1)." }
        let request = try plan.request(
            for: shot,
            id: UUID(),
            seed: 999,
            inputs: [],
            graph: graph,
            writtenPrompts: prompts
        )
        #expect(request.recipeID == (seconds <= 15 ? .clip : .longTake))
        #expect(request.expectedFrameCount == shot.frameCount)
        #expect(request.requestedSeconds == seconds)
        #expect(request.seedPolicy == .independentRandom)
        #expect(request.controls["27.continuity"]?.stringValue == "one take")
        let count = try #require(request.controls["27.shot_count"]?.intValue)
        #expect(request.branches.contains(.manualPrompts))
        #expect(request.graph["127"] == nil)
        #expect(request.beats.map(\.text) == (prompts ?? [shot.prompt?.text ?? ""]))
        let raw = try #require(request.controls["35.shots_json"]?.stringValue)
        let windows = try #require(JSONValue(parsing: raw).arrayValue)
        let lengths = try windows.map { try #require($0.objectValue?["seconds"]?.doubleValue) }
        #expect(Int((lengths.reduce(0, +) * 24).rounded()) == request.expectedFrameCount)
        #expect(windows.count == count)
        #expect(request.automaticVRAMProfile)
        #expect(request.graph["86"] == nil)
        if clip { #expect(count == 1) }
        if seconds == 24 { #expect(count == 2) }
        if seconds == 40 { #expect(count == 4) }
        #expect(request.controls["27.continuity.max_window_seconds"]?.doubleValue == (clip ? 33 : 15))
        #expect(request.controls["27.continuity.overlap_seconds"]?.doubleValue == 3)
        #expect(request.controls["27.continuity.refine_window_seconds"]?.doubleValue == 15.5)
        #expect(request.controls["27.continuity.stagger"]?.boolValue == true)
        #expect(request.controls["27.continuity.freenoise"]?.boolValue == true)
    }

    @Test func manualBoxCarriesReviewedAlignmentThroughNativeFieldParsing() throws {
        var shot = shot(seconds: 10)
        let alignment = "How the reference pictures align with the target video."
        let text = alignment + "\n\nintegrated_multimodal_description: The reader turns.\n\noverall_soundscape: Rain."
        shot.prompt = ShotPrompt(text: text, sceneRevision: 0, writtenBy: "template")
        let plan = ShotPlan()
        let request = try plan.request(for: shot, id: UUID(), seed: 12, inputs: [], graph: .bundled())
        #expect(request.reviewedPrompt == text)
        #expect(request.beats.first?.text == alignment + "\nThe reader turns.\n\noverall_soundscape: Rain.")
    }

    @MainActor @Test func writtenShotSurvivesReopeningAndBlockoutChangesUntilTheDraftIsRestored() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "The hall")
        var plan = try project.plan(sceneID: scene.id, shot: scene.shots[0])
        scene.shots[0].prompt = ShotPrompt(
            text: "A figure waits.",
            sceneRevision: scene.revision,
            writtenBy: "template"
        )
        #expect(plan.shotText(for: scene.shots[0]) == "A figure waits.")
        let own = "The figure opens the window."
        plan.writtenShot = own
        try project.savePlan(plan, sceneID: scene.id, shotID: scene.shots[0].id)
        plan = try ProductionProject.open(at: root).plan(sceneID: scene.id, shot: scene.shots[0])
        scene.shots[0].prompt?.text = "Light fills the hall."
        scene.revision += 1
        let shot = scene.shots[0]
        #expect(plan.shotText(for: shot) == own)
        let frozen = try await project.freezeTake(scene: scene, shot: shot, plan: plan, catalog: .bundled()) { _ in
            throw CancellationError()
        }
        #expect(frozen.request.reviewedPrompt == own)
        #expect(frozen.request.beats.first?.text == own)

        plan.writtenShot = " \n"
        #expect(plan.shotText(for: shot) == " \n")
        await #expect {
            try await project.freezeTake(scene: scene, shot: shot, plan: plan, catalog: .bundled()) { _ in
                throw CancellationError()
            }
        } throws: { $0.localizedDescription == "The Shot field is empty." }

        plan.writtenShot = nil
        #expect(plan.shotText(for: shot) == "Light fills the hall.")
        let restored = try plan.request(for: shot, id: UUID(), seed: 1, inputs: [], graph: .bundled())
        #expect(restored.beats.first?.text == "Light fills the hall.")
    }

    @Test(arguments: ["", "Tinted archival film"])
    func openingAndSavingAPlanPreservesItsNativeRenderFields(legacyStyle: String) throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Rain")
        var shot = scene.shots[0]
        let text = "Picture 1 aligns with the opening.\n\nintegrated_multimodal_description: The rain stops."
        shot.prompt = ShotPrompt(text: text, sceneRevision: scene.revision, writtenBy: "template")
        let folder = root.appendingPathComponent("scenes/\(scene.id)/shots/\(shot.id)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let style = legacyStyle.isEmpty ? "" : #""35.style":"\#(legacyStyle)","#
        let legacy = """
        {"version":5,"writtenShot":null,"routes":[],"fixedSeed":41,"branches":["manualPrompts"],
        "controls":{\(style)"35.soundscape":"A last drop falls.","35.music":"Quiet cello."}}
        """
        let url = folder.appendingPathComponent("plan.json")
        try Data(legacy.utf8).write(to: url)

        let migrated = try project.plan(sceneID: scene.id, shot: shot)
        #expect(migrated.version == ShotPlan.currentVersion)
        #expect(migrated.shotText(for: shot) == text)
        try project.savePlan(migrated, sceneID: scene.id, shotID: shot.id)
        #expect(try JSONValue(parsing: Data(contentsOf: url)).objectValue?["version"]?.intValue == ShotPlan
            .currentVersion)
        let reopened = try ProductionProject.open(at: root).plan(sceneID: scene.id, shot: shot)
        let request = try reopened.request(for: shot, id: UUID(), seed: 41, inputs: [], graph: .bundled())
        #expect(request.reviewedPrompt == text)
        #expect(request.batchCount == 1 && request.seedPolicy == .fixed)
        #expect(request.controls["35.style"]?.stringValue == legacyStyle)
        #expect(request.controls["35.soundscape"]?.stringValue == "A last drop falls.")
        #expect(request.controls["35.music"]?.stringValue == "Quiet cello.")
        let raw = try #require(request.controls["35.shots_json"]?.stringValue)
        let box = try #require(JSONValue(parsing: raw).arrayValue?.first?.objectValue)
        #expect(box["text"]?.stringValue == "Picture 1 aligns with the opening.\nThe rain stops.")

        shot.prompt?.text = "Fresh blocking."
        #expect(reopened.shotText(for: shot) == "Fresh blocking.")
    }

    @MainActor @Test func aLongTakeAtFifteenSecondsUsesOneWindowAndQueuesOneTake() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Rain")
        scene.shots[0].frameCount = ShotPlan.frameCount(seconds: 15)
        scene.shots[0].canvas = ShotCanvas(width: 768, height: 1024)
        let shot = scene.shots[0]
        let folder = root.appendingPathComponent("scenes/\(scene.id)/shots/\(shot.id)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let legacy = """
        {"version":5,"writtenShot":"The rain stops.","requestedSeconds":15,
        "fixedSeed":41,"routes":[],"branches":["manualPrompts"],"controls":{"27.continuity.max_window_seconds":10,
        "27.continuity.overlap_seconds":2,"27.continuity.refine_window_seconds":9,"27.continuity.freenoise":false,
        "27.continuity.stagger":false,"18.aspect_ratio.megapixels":1.25}}
        """
        try Data(legacy.utf8).write(to: folder.appendingPathComponent("plan.json"))
        let plan = try project.plan(sceneID: scene.id, shot: shot)
        let id = try #require(UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF"))
        let request = try plan.request(for: shot, id: id, seed: 41, inputs: [], graph: .bundled())
        #expect(request.recipeID == .clip && request.beats.map(\.frameCount) == [362])
        #expect(request.controls["27.shot_count"] == .int(1))
        #expect(request.requiresContinuousMovie)
        // The saved 15 s plan now needs a single window big enough for its snapped frame count.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let graphDigest = try sha256(encoder.encode(request.graph))
        #expect(graphDigest ==
            "7684ea28cbe8a9802cedf4efc9a16c2d2bf83d80ad3225799273151998ff086b")

        let frozen = try await project.freezeTake(scene: scene, shot: shot, plan: plan, catalog: .bundled()) { _ in
            throw CancellationError()
        }
        let jobs = ComputeJobList()
        jobs.makeBookmark = { Data($0.path.utf8) }
        try jobs.enqueueTakes([frozen], sceneID: scene.id, in: project, budget: 1)
        #expect(jobs.records.map(\.id) == [frozen.id])
        #expect(frozen.request.batchCount == 1 && frozen.request.seed == 41)
    }

    @Test func aFifteenSecondTakeRequiresTheCompleteMovie() throws {
        let shot = shot(seconds: 15)
        let plan = ShotPlan(branches: [.manualPrompts])
        let id = UUID()
        let request = try plan.request(for: shot, id: id, seed: 7, inputs: [], graph: .bundled())
        let take = TakeRecord(takeID: id, shotID: shot.id, sceneRevision: 0, request: request, inputs: [])
        let truncated = TakeMedia(
            startSeconds: 0, frameCount: 1, frameRateNumerator: 24, frameRateDenominator: 1,
            durationSeconds: 1.0 / 24, presentationTimes: [0], width: 1024, height: 1024, audioTracks: 0
        )
        #expect(request.beats.count == 1 && !take.accepts(truncated))
    }

    @MainActor @Test func removingBlockingOmitsItsMovie() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Doorway")
        let shot = scene.shots[0]
        var plan = ShotPlan(writtenShot: "The door opens.")
        plan.branches.insert(.controlVideo)
        let record = try await project.freezeTake(scene: scene, shot: shot, plan: plan, catalog: .bundled()) { _ in
            throw CancellationError()
        }
        #expect(!record.request.branches.contains(.controlVideo))
        #expect(record.inputs.isEmpty)
    }

    @Test func switchingBackToRefPackMethodResetsAdapterStrengthWhileKeepingBuildID() {
        var route = ShotRoute(slug: "mara", method: .refpack, buildID: "mara-refpack-1")
        route = route.selectingMethod(.adapter)
        route.strength = 0.65
        let back = route.selectingMethod(.refpack)
        #expect(back.method == .refpack)
        #expect(back.buildID == "mara-refpack-1")
        #expect(back.strength == 1)
    }

    @Test func aRouteMethodThePlanNoLongerKnowsFailsToDecode() throws {
        func plan(_ method: String) -> Data {
            Data(#"{"version":5,"branches":[],"controls":{},"routes":[{"slug":"mara","method":"\#(method)"}]}"#.utf8)
        }
        #expect(try JSONDecoder().decode(ShotPlan.self, from: plan("adapter")).routes[0].method == .adapter)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(ShotPlan.self, from: plan("reference")) }
    }
}
