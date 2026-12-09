@testable import ConceptStudio
import Foundation
import PrevisCore
import Testing

@MainActor
@Suite("Production home decisions and recents")
struct ProductionHomeSummaryTests {
    @Test func reviewPlanAndPictureComeFromAcrossTheProject() async throws {
        let directory = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (defaults, suite) = try temporaryPreferences()
        defer { defaults.removePersistentDomain(forName: suite) }
        var project = try ProductionProject.create(at: directory)
        var rooftop = try project.createScene(named: "Rooftop")
        let market = try project.createScene(named: "Market")
        rooftop.shots[0].prompt = ShotPrompt(
            text: "Cross the roof.",
            sceneRevision: rooftop.revision,
            writtenBy: "test"
        )
        try ShotsDocumentFile.save(
            .init(version: ShotsDocument.currentVersion, scenes: [rooftop]),
            to: project.shotsURL(for: rooftop.id)
        )
        try project.reloadScenes()
        let member = project.newAsset(name: "Coat", role: .outfit)
        try project.storeAsset(member)
        let file = directory.appendingPathComponent("coat.jpg")
        try Data().write(to: file)
        try project.addPictures([file], cuts: [:], to: member.id)
        let shot = rooftop.shots[0]
        let take = try await ProductionMovieFixture.deliver(
            in: project,
            sceneID: rooftop.id,
            shotID: shot.id,
            frames: 9
        )
        let home = try await ProductionHomeSummary.load(project, defaults: defaults)
        #expect(home.waiting.map(\.link) == ["Review takes", "Plan shot", "Review pictures"])
        #expect(home.waiting.map(\.area) == [rooftop.name, market.name, "Cast & World"])
        #expect(home.scenes[market.id]?.facts.detail == "Storyboard · 1 card")
        #expect(home.newest?.label == "\(rooftop.name) · \(shot.name) · take 1")
        ShotTakeVisits.record([take], projectID: project.id, sceneID: rooftop.id, shotID: shot.id, defaults: defaults)
        let after = try await ProductionHomeSummary.load(project, defaults: defaults)
        #expect(after.waiting.map(\.link) == ["Plan shot", "Review pictures"])

        let marketShot = market.shots[0]
        var marketPlan = try project.plan(sceneID: market.id, shot: marketShot)
        marketPlan.writtenShot = "A vendor rolls up the awning."
        try project.savePlan(marketPlan, sceneID: market.id, shotID: marketShot.id)
        let planned = try await ProductionHomeSummary.load(project, defaults: defaults)
        #expect(!planned.waiting.contains { $0.link == "Plan shot" })
        marketPlan.version = ShotPlan.currentVersion + 1
        try project.savePlan(marketPlan, sceneID: market.id, shotID: marketShot.id)
        let futurePlan = try await ProductionHomeSummary.load(project, defaults: defaults)
        #expect(futurePlan.newest?.url == home.newest?.url)
        #expect(futurePlan.waiting.map(\.link) == ["Review pictures"])

        var rooftopPlan = try project.plan(sceneID: rooftop.id, shot: shot)
        rooftopPlan.writtenShot = ""
        try project.savePlan(rooftopPlan, sceneID: rooftop.id, shotID: shot.id)
        let updated = try await ProductionHomeSummary.load(project, defaults: defaults)
        #expect(updated.waiting.filter { $0.link == "Plan shot" }.map(\.area) == [rooftop.name])
    }

    @Test func repeatedPlacementsDoNotDoubleCountTheChosenShot() {
        let scene = ShotsSamples.twoPersonWalk().scenes[0]
        let first = scene.shots[0]
        var edit = SceneEdit()
        edit.append(shotID: first.id)
        edit.append(shotID: first.id)
        edit.chosenTakeByShot[first.id] = UUID().uuidString
        edit.chosenTakeByShot["deleted"] = UUID().uuidString
        let summary = SceneRowSummary(scene: scene, edit: edit, duration: 62.1)
        #expect(summary.durationLabel == "1:02")
        #expect(summary.detail.hasSuffix(" · 1 chosen"))
        #expect(!summary.storyboard)
    }

    @Test func durationReadsMeasuredPresentationTimesAcrossRepeatedTrims() {
        let scene = ShotsSamples.twoPersonWalk().scenes[0]
        let shot = scene.shots[0]
        var edit = SceneEdit()
        edit.append(shotID: shot.id)
        edit.append(shotID: shot.id)
        edit.chosenTakeByShot[shot.id] = UUID().uuidString
        edit.placements[0].inFrame = 1
        edit.placements[0].outFrameExclusive = 3
        edit.placements[1].outFrameExclusive = 1
        // Three frames on an irregular source clock. The first placement spans frames 1 and 2.
        let movie = TakeMedia(
            startSeconds: 0,
            frameCount: 3,
            frameRateNumerator: 3,
            frameRateDenominator: 2,
            durationSeconds: 2,
            presentationTimes: [3, 3.25, 4],
            width: 8,
            height: 8,
            audioTracks: 0
        )
        #expect(SceneRowSummary.recordedDuration(scene, edit: edit, media: [shot.id: movie]) == 2)
        #expect(SceneRowSummary.recordedDuration(scene, edit: edit, media: [:]) == nil)
        edit.placements[0].outFrameExclusive = 4
        #expect(SceneRowSummary.recordedDuration(scene, edit: edit, media: [shot.id: movie]) == nil)
    }

    @Test func sceneVisitsKeepTheExistingFolderBookmarkAndUpdateRecency() throws {
        let (defaults, suite) = try temporaryPreferences()
        defer { defaults.removePersistentDomain(forName: suite) }
        let folder = temporaryTestDirectory()
        let recents = RecentProjects(preferences: defaults)
        let original = RecentProjects.Entry(path: folder.path, bookmark: Data([1, 2]))
        try defaults.set(JSONEncoder().encode([original]), forKey: RecentProjects.key)
        let now = Date(timeIntervalSince1970: 100)
        recents.rememberScene("first", in: folder, at: now)
        recents.rememberScene("other", in: folder, at: now.addingTimeInterval(2))
        recents.forgetScene("first", in: folder.path)
        let updated = try #require(recents.entries.first)
        #expect(updated.bookmark == original.bookmark)
        #expect(updated.sceneVisits == ["other": now.addingTimeInterval(2)])
        #expect(updated.lastOpened == now.addingTimeInterval(2))
    }
}
