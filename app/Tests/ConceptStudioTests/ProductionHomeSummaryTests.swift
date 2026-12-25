@testable import ConceptStudio
import Foundation
import PrevisCore
import Testing

@MainActor
@Suite("Production home decisions and recents")
struct ProductionHomeSummaryTests {
    @Test func onlyTakeDecisionsAppearAlongsideUnfinishedPlansAndPictures() async throws {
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
        #expect(home.waiting.map(\.link) == ["Review takes"])
        #expect(home.waiting.map(\.area) == [rooftop.name])
        #expect(home.scenes[market.id]?.facts.detail == "Storyboard · 1 card")
        #expect(home.newest?.label == "\(rooftop.name) · \(shot.name) · take 1")
        ShotTakeVisits.record([take], projectID: project.id, sceneID: rooftop.id, shotID: shot.id, defaults: defaults)
        let after = try await ProductionHomeSummary.load(project, defaults: defaults)
        #expect(after.waiting.isEmpty)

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
        #expect(futurePlan.waiting.isEmpty)

        var rooftopPlan = try project.plan(sceneID: rooftop.id, shot: shot)
        rooftopPlan.writtenShot = ""
        try project.savePlan(rooftopPlan, sceneID: rooftop.id, shotID: shot.id)
        let updated = try await ProductionHomeSummary.load(project, defaults: defaults)
        #expect(updated.waiting.isEmpty)
    }

    @Test func choosingAnEarlierTakeSettlesAllExistingAlternativesAcrossReopen() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suite) = try temporaryPreferences()
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = try await ProductionMovieFixture.repeatedTake(at: root)
        let project = try ProductionProject.open(at: root)
        let settled = try await ProductionHomeSummary.load(project, defaults: defaults)
        #expect(settled.waiting.isEmpty)
        let scene = fixture.sceneID
        let shot = fixture.shotID
        let alternative = try await ProductionMovieFixture.deliver(in: project, sceneID: scene, shotID: shot, frames: 9)
        let change = try await ProductionHomeSummary.load(project, defaults: defaults)
        let review = try #require(change.waiting.first)
        #expect(review.keep == "Keep Take 1")
        guard case let .review(_, _, _, selected) = review.action else {
            Issue.record("Expected a review")
            return
        }
        #expect(selected == alternative.id)
        let now = Date()
        let later = now.addingTimeInterval(3600)
        review.hide(in: defaults, until: later)
        let reopened = try ProductionProject.open(at: root)
        let hidden = try await ProductionHomeSummary.load(reopened, defaults: defaults, now: now)
        #expect(hidden.waiting.isEmpty)
        #expect(hidden.nextReminder == later)
        let due = try await ProductionHomeSummary.load(reopened, defaults: defaults, now: later)
        #expect(due.waiting.count == 1)
        review.hide(in: defaults)
        let dismissed = try await ProductionHomeSummary.load(reopened, defaults: defaults, now: later)
        #expect(dismissed.waiting.isEmpty && dismissed.nextReminder == nil)
        _ = try await ProductionMovieFixture.deliver(in: reopened, sceneID: scene, shotID: shot, frames: 4)
        let latest = try await ProductionHomeSummary.load(reopened, defaults: defaults)
        #expect(latest.waiting.count == 1)
        #expect(try reopened.edit(for: scene).chosenTakeByShot[shot] == fixture.chosen.uuidString)
    }

    @Test func viewingMultipleTakesDoesNotChooseOneAndLegacyChoicesSkipEarlierMovies() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suite) = try temporaryPreferences()
        defer { defaults.removePersistentDomain(forName: suite) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "The sea at work")
        let shot = scene.shots[0].id
        let a = try await ProductionMovieFixture.deliver(in: project, sceneID: scene.id, shotID: shot, frames: 4)
        let b = try await ProductionMovieFixture.deliver(in: project, sceneID: scene.id, shotID: shot, frames: 9)
        ShotTakeVisits.record([a, b], projectID: project.id, sceneID: scene.id, shotID: shot, defaults: defaults)
        let unchosen = try await ProductionHomeSummary.load(project, defaults: defaults)
        #expect(unchosen.waiting.count == 1)
        #expect(unchosen.waiting.first?.keep == nil)
        defaults.removePersistentDomain(forName: suite)
        var legacy = try project.edit(for: scene.id)
        let original = legacy
        legacy.chosenTakeByShot[shot] = b.id.uuidString
        try project.saveEdit(legacy, replacing: original, for: scene.id)
        let after = try await ProductionHomeSummary.load(project, defaults: defaults)
        #expect(after.waiting.isEmpty)
    }

    @Test func choosingDuringARenderDoesNotSettleItsLaterFailure() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suite) = try temporaryPreferences()
        defer { defaults.removePersistentDomain(forName: suite) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Fork")
        let shot = scene.shots[0].id
        let first = try await ProductionMovieFixture.deliver(in: project, sceneID: scene.id, shotID: shot, frames: 4)
        var next = TakeRecord(
            takeID: UUID(), shotID: shot, sceneRevision: 1,
            request: .init(recipeID: .clip, seed: 2, expectedFrameCount: 124, graph: [:]), inputs: []
        )
        next.execution.state = .running
        try project.saveTake(next, sceneID: scene.id)
        func chooseFirst() async throws {
            let choice = try await project.prepareChoice(sceneID: scene.id, shotID: shot, takeID: first.id)
            try project.commitChoice(choice)
        }
        try await chooseFirst()
        next.execution.state = .failed
        next.execution.failure = "Worker failed"
        try project.saveTake(next, sceneID: scene.id)
        let failed = try await ProductionHomeSummary.load(project, defaults: defaults)
        #expect(failed.waiting.map(\.link) == ["Open takes"])
        try await chooseFirst()
        let settled = try await ProductionHomeSummary.load(project, defaults: defaults)
        #expect(settled.waiting.isEmpty)
    }

    @Test func failedAttemptNeedsActionUntilDismissedStoppedOrSuperseded() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suite) = try temporaryPreferences()
        defer { defaults.removePersistentDomain(forName: suite) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Fork")
        let shot = scene.shots[0].id
        func fail(_ reason: String) throws {
            var take = TakeRecord(
                takeID: UUID(),
                shotID: shot,
                sceneRevision: 1,
                request: .init(recipeID: .clip, seed: 1, expectedFrameCount: 124, graph: [:]),
                inputs: []
            )
            take.execution.state = .failed
            take.execution.failure = reason
            try project.saveTake(take, sceneID: scene.id)
        }
        try fail("Worker failed")
        let failure = try await ProductionHomeSummary.load(project, defaults: defaults)
        let item = try #require(failure.waiting.first)
        #expect(item.link == "Open takes")
        item.hide(in: defaults)
        let quiet = try await ProductionHomeSummary.load(project, defaults: defaults)
        #expect(quiet.waiting.isEmpty)
        try fail("Try again")
        let retry = try await ProductionHomeSummary.load(project, defaults: defaults)
        #expect(retry.waiting.count == 1)
        try fail(TakeExecution.StopReason.stopped.rawValue)
        let stopped = try await ProductionHomeSummary.load(project, defaults: defaults)
        #expect(stopped.waiting.isEmpty)
    }

    @Test func viewingTheOnlyNewTakeHidesTheWholeSection() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suite) = try temporaryPreferences()
        defer { defaults.removePersistentDomain(forName: suite) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Landing")
        let take = try await ProductionMovieFixture.deliver(
            in: project, sceneID: scene.id, shotID: scene.shots[0].id, frames: 9
        )
        let session = StudioSession(
            preferences: defaults, secrets: MemorySecretStore(), computeURL: root.appendingPathComponent("jobs.json")
        )
        session.production = project
        var reviewed = false
        let home = ProductionHome(session: session, review: { _ in reviewed = true })
        let controls = ShotControls(content: home)
        defer { controls.close() }
        try await controls.requireText("Waiting on you")
        try await controls.press("Review takes")
        #expect(reviewed)
        #expect(await eventually(within: 5) { !controls.containsText("Waiting on you") })
        #expect(try project.edit(for: scene.id).chosenTakeByShot[take.shotID] == nil)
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
