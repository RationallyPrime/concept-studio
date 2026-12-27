import AppKit
import AVFoundation
import AVKit
import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import SwiftUI
import Testing

@Suite("Blind A/B take review", .serialized)
@MainActor
struct BlindTakeReviewTests {
    fileprivate struct SeededShot {
        let root: URL
        let project: ProductionProject
        let scene: PrevisScene
        let shot: Shot
        let first: TakeRecord
        let second: TakeRecord
        let firstMovieDigest: String
        let secondMovieDigest: String
    }

    @Test func concealsTakeDetailsUntilVerdictAndRevealAndLocksAfterReveal() async throws {
        let seeded = try await makeSeededShot()
        defer { try? FileManager.default.removeItem(at: seeded.root) }
        let takes = try seeded.project.takes(sceneID: seeded.scene.id, shotID: seeded.shot.id)

        var review = try BlindTakeReview.create(
            sceneID: seeded.scene.id,
            shotID: seeded.shot.id,
            first: seeded.first,
            second: seeded.second,
            swapped: false
        )

        let presentation = review.presentation()
        #expect(presentation.slots.map(\.label) == ["Clip A", "Clip B"])
        #expect(!presentation.hasVerdict && !presentation.isRevealed)
        #expect(presentation.slots.allSatisfy {
            $0.reelID != seeded.first.takeID && $0.reelID != seeded.second.takeID
        })

        #expect(throws: StudioError.self) {
            _ = try review.reveal(takes: takes, chosenTakeID: seeded.first.takeID)
        }
        #expect(throws: StudioError.self) {
            _ = try review.revealedComparison(takes: takes, chosenTakeID: seeded.first.takeID)
        }

        // Missing any separate criterion is rejected.
        var incompleteCriteria = fullCriteria()
        incompleteCriteria.removeValue(forKey: .sound)
        #expect(throws: StudioError.self) {
            try review.recordVerdict(BlindTakeReview.Verdict(
                usability: .onlyA,
                preference: .a,
                criteria: incompleteCriteria
            ))
        }

        let verdict = BlindTakeReview.Verdict(
            usability: .onlyA,
            preference: .a,
            criteria: fullCriteria(picture: .a, motion: .b, identity: .tie, sound: .neither),
            notes: "  Clip A holds the silhouette better.  "
        )
        try review.recordVerdict(verdict)
        #expect(review.presentation().hasVerdict && !review.presentation().isRevealed)
        #expect(review.verdict?.notes == "Clip A holds the silhouette better.")

        // Still concealed until explicitly revealed.
        #expect(throws: StudioError.self) {
            _ = try review.revealedComparison(takes: takes, chosenTakeID: seeded.first.takeID)
        }

        let revealed = try review.reveal(takes: takes, chosenTakeID: seeded.first.takeID)
        #expect(review.isRevealed)
        #expect(revealed.a.takeID == seeded.first.takeID)
        #expect(revealed.a.takeTitle == "Take 1" && revealed.a.isChosen)
        #expect(revealed.a.elapsedText == "184.25 s")
        #expect(revealed.a.delayText == "12.40 s")
        #expect(revealed.a.executionText == "165.00 s")
        #expect(revealed.a.workerTimingText == "stage 1.50 s · render 160.20 s · stream 3.10 s")
        let totalCostA = 0.47.formatted(.currency(code: "USD"))
        let renderCostA = 0.42.formatted(.currency(code: "USD"))
        let costB = 0.19.formatted(.currency(code: "USD"))
        #expect(revealed.a.costText.contains(totalCostA) && revealed.a.costText.contains(renderCostA))
        #expect(revealed.b.takeID == seeded.second.takeID)
        #expect(revealed.b.takeTitle == "Take 2" && !revealed.b.isChosen)
        #expect(revealed.b.elapsedText == "Unmeasured")
        #expect(revealed.b.delayText == nil && revealed.b.executionText == nil)
        #expect(revealed.b.costText.contains(costB))

        // Once revealed, the blind verdict cannot be rewritten.
        #expect(throws: StudioError.self) {
            try review.recordVerdict(BlindTakeReview.Verdict(
                usability: .neither,
                preference: .neither,
                criteria: fullCriteria()
            ))
        }
    }

    @Test(arguments: [false, true])
    func persistsPrivatelyAndPreservesSwappedAssignmentAndVerdictOnReopen(swapped: Bool) async throws {
        let seeded = try await makeSeededShot()
        defer { try? FileManager.default.removeItem(at: seeded.root) }

        let editBefore = try seeded.project.edit(for: seeded.scene.id)
        let firstURL = try seeded.project.reviewMovieURL(
            #require(seeded.first.completedMovie),
            sceneID: seeded.scene.id,
            shotID: seeded.shot.id,
            takeID: seeded.first.takeID
        )
        let secondURL = try seeded.project.reviewMovieURL(
            #require(seeded.second.completedMovie),
            sceneID: seeded.scene.id,
            shotID: seeded.shot.id,
            takeID: seeded.second.takeID
        )

        var review = try BlindTakeReview.create(
            sceneID: seeded.scene.id,
            shotID: seeded.shot.id,
            first: seeded.first,
            second: seeded.second,
            swapped: swapped
        )
        try seeded.project.saveBlindReview(review)

        // Verify private file path and owner-only permissions.
        let fileURL = try seeded.project.blindReviewsURL(sceneID: seeded.scene.id, shotID: seeded.shot.id)
        #expect(FileManager.default.fileExists(atPath: fileURL.path))
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o600)

        try review.recordVerdict(BlindTakeReview.Verdict(
            usability: .both,
            preference: .tie,
            criteria: fullCriteria(picture: .b, motion: .a, identity: .tie, sound: .notApplicable),
            notes: "Both usable; slight motion win on A."
        ))
        try seeded.project.saveBlindReview(review)

        // Reopen the production from disk and verify exact assignment + verdict survival.
        let reopened = try ProductionProject.open(at: seeded.root)
        let loaded = try reopened.blindReviews(sceneID: seeded.scene.id, shotID: seeded.shot.id)
        #expect(loaded.count == 1)
        var restored = try #require(loaded.first)
        #expect(restored == review)
        #expect(restored.matchesPair(seeded.first.takeID, seeded.second.takeID))
        #expect(restored.matchesPair(seeded.second.takeID, seeded.first.takeID))
        #expect(restored.takeID(for: .a) == (swapped ? seeded.second.takeID : seeded.first.takeID))
        #expect(restored.takeID(for: .b) == (swapped ? seeded.first.takeID : seeded.second.takeID))
        #expect(restored.verdict?.usability == .both)
        #expect(restored.verdict?.preference == .tie)
        #expect(restored.verdict?.criteria[.sound] == .notApplicable)
        #expect(!restored.isRevealed)

        let takes = try reopened.takes(sceneID: seeded.scene.id, shotID: seeded.shot.id)
        let revealed = try restored.reveal(takes: takes, chosenTakeID: seeded.first.takeID)
        try reopened.saveBlindReview(restored)

        #expect(revealed.a.takeTitle == (swapped ? "Take 2" : "Take 1"))
        #expect(revealed.b.takeTitle == (swapped ? "Take 1" : "Take 2"))
        #expect(revealed.preferredTakeSummary == "Tie")
        #expect(revealed.usableTakeSummary.contains("Both"))

        // Reopen again after reveal: revealedAt and verdict survive intact.
        let afterReveal = try #require(
            try ProductionProject.open(at: seeded.root)
                .blindReviews(sceneID: seeded.scene.id, shotID: seeded.shot.id)
                .first
        )
        #expect(afterReveal.isRevealed)
        #expect(try afterReveal.revealedComparison(takes: takes, chosenTakeID: seeded.first.takeID) == revealed)

        // Chosen take, take verdicts, and original movie bytes must be untouched.
        #expect(try reopened.edit(for: seeded.scene.id) == editBefore)
        #expect(try reopened.verdicts(sceneID: seeded.scene.id, take: seeded.first).isEmpty)
        #expect(try reopened.verdicts(sceneID: seeded.scene.id, take: seeded.second).isEmpty)
        #expect(try RunArtifacts.sha256(of: firstURL) == seeded.firstMovieDigest)
        #expect(try RunArtifacts.sha256(of: secondURL) == seeded.secondMovieDigest)
    }

    @Test func supportsNeitherOutcomeUnmeasuredCostsAndRejectsInvalidPairs() async throws {
        let seeded = try await makeSeededShot()
        defer { try? FileManager.default.removeItem(at: seeded.root) }

        var unmeasured = seeded.second
        unmeasured.cost.gpuCost = nil
        unmeasured.cost.encoderCost = nil
        unmeasured.execution.submittedAt = nil
        unmeasured.execution.deliveredAt = nil
        try seeded.project.saveTake(unmeasured, sceneID: seeded.scene.id)

        // Same take twice is rejected.
        #expect(throws: StudioError.self) {
            _ = try BlindTakeReview.create(
                sceneID: seeded.scene.id, shotID: seeded.shot.id, first: seeded.first, second: seeded.first
            )
        }
        // Take from another shot is rejected.
        var otherShotTake = seeded.second
        otherShotTake.execution.state = .waiting
        #expect(throws: StudioError.self) {
            _ = try BlindTakeReview.create(
                sceneID: seeded.scene.id, shotID: seeded.shot.id, first: seeded.first, second: otherShotTake
            )
        }

        let takes = try seeded.project.takes(sceneID: seeded.scene.id, shotID: seeded.shot.id)
        var review = try BlindTakeReview.create(
            sceneID: seeded.scene.id, shotID: seeded.shot.id, first: seeded.first, second: unmeasured, swapped: false
        )
        try review.recordVerdict(BlindTakeReview.Verdict(
            usability: .neither,
            preference: .neither,
            criteria: fullCriteria(picture: .neither, motion: .neither, identity: .neither, sound: .neither)
        ))
        let revealed = try review.reveal(takes: takes)
        #expect(revealed.usableTakeSummary == "Neither")
        #expect(revealed.preferredTakeSummary == "Neither")
        #expect(revealed.b.elapsedText == "Unmeasured")
        #expect(revealed.b.costText == "Unmeasured")
    }

    @Test func blindClockPlaysEitherWithSoundNoAudioMixingComparesSameInstantAndReplays() async throws {
        let seeded = try await makeSeededShot(firstDialogue: true, secondDialogue: true)
        defer { try? FileManager.default.removeItem(at: seeded.root) }
        let takes = try seeded.project.takes(sceneID: seeded.scene.id, shotID: seeded.shot.id)

        let review = try BlindTakeReview.create(
            sceneID: seeded.scene.id,
            shotID: seeded.shot.id,
            first: seeded.first,
            second: seeded.second,
            swapped: true
        )
        let reels = try seeded.project.blindReviewReels(for: review, takes: takes)
        #expect(reels.count == 2)
        #expect(reels[0].id == review.slotAReelID && reels[1].id == review.slotBReelID)
        #expect(reels[0].audioTracks > 0 && reels[1].audioTracks > 0)

        let clock = TakeReviewClock()
        clock.configure(reels, plannedFrames: seeded.shot.frameCount)
        defer { clock.pause() }
        for reel in reels {
            #expect(await reel.waitUntilReady())
        }

        // Default audio selects at most one reel — never mixes both.
        #expect(reels.filter { !$0.player.isMuted }.count == 1)

        // Switching to Clip B mutes Clip A first and plays only B.
        clock.listen(to: .init(reel: reels[1].id, index: 0))
        #expect(reels[0].player.isMuted && !reels[1].player.isMuted)

        // Switching back to Clip A mutes Clip B and plays only A.
        clock.listen(to: .init(reel: reels[0].id, index: 0))
        #expect(!reels[0].player.isMuted && reels[1].player.isMuted)

        clock.listen(to: nil)
        #expect(reels[0].player.isMuted && reels[1].player.isMuted)

        // Comparing the same instant across Side by side and Flip keeps the exact shot frame.
        clock.scrub(to: 4)
        #expect(clock.frame == 4)
        clock.mode = .flip
        clock.selected = reels[0].id
        #expect(clock.displayedReels.map(\.id) == [reels[0].id])
        clock.flip()
        #expect(clock.displayedReels.map(\.id) == [reels[1].id])
        #expect(clock.frame == 4)

        // Replay from unmarked span resets to frame 0 and starts playing.
        clock.scrub(to: 6)
        clock.replay()
        #expect(clock.frame == 0 && clock.playing)
        clock.pause()

        // Replay with a marked span starts from the marked in-point.
        clock.markIn(at: 2)
        clock.markOut(at: 6)
        clock.scrub(to: 5)
        clock.replay()
        #expect(clock.frame == 2 && clock.playing)
        clock.pause()
    }

    @Test func newRoundUsesTheDisplayedPairAndAudioFollowsSilentFlips() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let seeded = try await makeSeededShot(secondDialogue: false)
        let prefs = IsolatedDefaults()
        defer {
            try? FileManager.default.removeItem(at: seeded.root)
            prefs.remove()
        }
        let third = try await ProductionMovieFixture.deliver(
            in: seeded.project, sceneID: seeded.scene.id, shotID: seeded.shot.id, frames: 9, dialogue: true
        )
        let takes = try seeded.project.takes(sceneID: seeded.scene.id, shotID: seeded.shot.id)
        var saved = try BlindTakeReview.create(
            sceneID: seeded.scene.id, shotID: seeded.shot.id, first: third, second: seeded.second, swapped: false
        )
        try saved.recordVerdict(.init(usability: .both, preference: .tie, criteria: fullCriteria()))
        _ = try saved.reveal(takes: takes, chosenTakeID: seeded.first.takeID)
        try seeded.project.saveBlindReview(saved)
        let clock = TakeReviewClock()
        clock.mode = .flip
        let controls = ShotControls(
            content: BlindTakeReviewView(
                session: makeTestSession(preferences: prefs.defaults), project: seeded.project,
                scene: seeded.scene, shot: seeded.shot, takes: takes,
                initialPair: (seeded.first.takeID, seeded.second.takeID), initialReviewID: saved.id,
                clock: clock, onClose: {}
            ),
            size: CGSize(width: 980, height: 680)
        )
        defer { controls.close(); clock.pause() }
        try await controls.requireText("Revealed settings, timings & costs")
        try await controls.press("Flip A/B")
        #expect(clock.reels.allSatisfy { $0.player.isMuted })
        try await controls.press("Flip A/B")
        #expect(clock.audible?.reel == saved.slotAReelID)
        #expect(clock.reels.filter { !$0.player.isMuted }.map(\.id) == [saved.slotAReelID])
        clock.listen(to: nil)
        try await controls.press("Flip A/B")
        try await controls.press("Flip A/B")
        #expect(clock.audible == nil && clock.reels.allSatisfy { $0.player.isMuted })
        try await controls.press("New blind round")
        let reviews = try seeded.project.blindReviews(sceneID: seeded.scene.id, shotID: seeded.shot.id)
        let fresh = try #require(reviews.first { $0.id != saved.id })
        #expect(fresh.matchesPair(seeded.second.takeID, third.takeID))
        #expect(fresh.verdict == nil && !fresh.isRevealed)
        let file = try seeded.project.blindReviewsURL(sceneID: seeded.scene.id, shotID: seeded.shot.id)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test func offscreenUIConcealsUntilVerdictRevealsAfterDecisionAndReopensPreserved() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let seeded = try await makeSeededShot()
        let prefs = IsolatedDefaults()
        defer {
            try? FileManager.default.removeItem(at: seeded.root)
            prefs.remove()
        }
        let session = makeTestSession(preferences: prefs.defaults)
        let takes = try seeded.project.takes(sceneID: seeded.scene.id, shotID: seeded.shot.id)
        let clock = TakeReviewClock()
        defer { clock.pause() }

        let controls = ShotControls(
            content: BlindTakeReviewView(
                session: session,
                project: seeded.project,
                scene: seeded.scene,
                shot: seeded.shot,
                takes: takes,
                initialPair: (seeded.first.takeID, seeded.second.takeID),
                swappedForNewReview: true,
                clock: clock,
                onClose: {}
            ),
            size: CGSize(width: 980, height: 680)
        )
        defer { controls.close() }

        try await controls.requireText("Blind A/B")
        try await controls.requireText("Concealed until verdict")
        #expect(await eventually(within: 10) {
            Self.playerViews(in: controls.host).count == 2 && clock.reels.count == 2
        })
        #expect(controls.host.window?.isVisible == false)

        // Concealment check across the entire rendered accessibility tree before verdict.
        let totalCostA = 0.47.formatted(.currency(code: "USD"))
        let renderCostA = 0.42.formatted(.currency(code: "USD"))
        let costB = 0.19.formatted(.currency(code: "USD"))
        let beforeText = Self.allAccessibilityText(in: controls.host)
        #expect(beforeText.contains("Clip A") && beforeText.contains("Clip B"))
        for secret in [
            "Take 1", "Take 2", "secret-alpha-run", "secret-beta-run",
            "91021", "77409", renderCostA, totalCostA, costB, "184.25 s", "Chosen",
        ] {
            #expect(!beforeText.contains(secret), "Concealed metadata leaked before verdict: \(secret)")
        }

        // Switching sound via the UI button never mixes both streams.
        try await controls.press("Listen to Clip B")
        #expect(clock.reels.filter { !$0.player.isMuted }.count == 1)
        #expect(clock.audible?.reel == clock.reels[1].id)

        // Record usability, preference, and all four separate checks through the real controls.
        try await controls.press("Usable: Both")
        try await controls.press("Preferred: Clip A")
        try await controls.press("Picture: A")
        try await controls.press("Motion: Tie")
        try await controls.press("Identity: A")
        try await controls.press("Sound: B")
        try await controls.press("Save verdict")
        try await controls.requireText("Blind verdict saved privately. Choose Reveal settings & costs when ready.")

        // Still concealed after saving verdict until Reveal is chosen.
        let savedNotRevealed = Self.allAccessibilityText(in: controls.host)
        #expect(!savedNotRevealed.contains("secret-alpha-run"))
        #expect(!savedNotRevealed.contains("91021"))

        try await controls.press("Reveal settings & costs")
        try await controls.requireText("Revealed settings, timings & costs")
        let afterReveal = Self.allAccessibilityText(in: controls.host)
        for revealedToken in [
            "Clip A · Take 2", "Clip B · Take 1", "91021", "77409",
            "184.25 s", totalCostA, costB, "Unmeasured", "As made",
        ] {
            #expect(afterReveal.contains(revealedToken), "Missing revealed field: \(revealedToken)")
        }

        try await verifyReopenedOffscreen(seeded: seeded, session: session)
    }

    @Test func takeReviewEntryOpensBlindComparisonWithoutDuplicatePlayers() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let seeded = try await makeSeededShot()
        let prefs = IsolatedDefaults()
        defer {
            try? FileManager.default.removeItem(at: seeded.root)
            prefs.remove()
        }
        let session = makeTestSession(preferences: prefs.defaults)
        let takes = try seeded.project.takes(sceneID: seeded.scene.id, shotID: seeded.shot.id)

        let controls = ShotControls(
            content: TakeReview(
                session: session,
                project: seeded.project,
                scene: seeded.scene,
                shot: seeded.shot,
                takes: takes,
                selectedTakeID: seeded.second.takeID,
                onClose: {},
                onChoose: { _ in }
            ),
            size: CGSize(width: 1100, height: 760)
        )
        defer { controls.close() }

        try await controls.requireText("Blind A/B…")
        try await controls.press("Blind A/B…")
        try await controls.requireText("Concealed until verdict")
        #expect(await eventually(within: 10) {
            Self.playerViews(in: controls.host).count == 2
        })
        let blindText = Self.allAccessibilityText(in: controls.host)
        #expect(blindText.contains("Clip A") && blindText.contains("Clip B"))
        #expect(!blindText.contains("91021") && !blindText.contains("77409"))

        // Returning to Take review restores the normal review surface.
        try await controls.press("Take review")
        try await controls.requireText("Blind A/B…")
    }
}

private extension BlindTakeReviewTests {
    func makeSeededShot(
        firstDialogue: Bool = true,
        secondDialogue: Bool = true
    ) async throws -> SeededShot {
        let root = temporaryTestDirectory("BlindTakeReview")
        var project = try ProductionProject.create(at: root, name: "Blind Study")
        let scene = try project.createScene(named: "Kitchen")
        let shot = try #require(scene.shots.first)

        var first = try await ProductionMovieFixture.deliver(
            in: project, sceneID: scene.id, shotID: shot.id, frames: 9, dialogue: firstDialogue
        )
        first.runName = "secret-alpha-run"
        first.runNumber = 1
        first.request.seed = 91021
        first.request.renderModel = .h3
        first.execution.renderEndpoint = RunPodServerless.Endpoint(
            endpointID: "ep-test", templateID: "tpl-test", image: "ghcr.io/example/h3@sha256:abc"
        )
        first.execution.hardware = "RTX 5090"
        let submitted = Date(timeIntervalSince1970: 1_760_000_000)
        first.execution.submittedAt = submitted
        first.execution.deliveredAt = submitted.addingTimeInterval(184.25)
        first.execution.workerTiming = ServerlessMovie.Timing([
            "stage_s": .double(1.5),
            "render_s": .double(160.2),
            "stream_s": .double(3.1),
        ])
        first.cost.serverlessDelayMS = 12400
        first.cost.serverlessExecutionMS = 165_000
        first.cost.gpuCost = 0.42
        first.cost.encoderCost = 0.05
        first.cost.basis = "Measured serverless execution plus split encode."
        try project.saveTake(first, sceneID: scene.id)

        var second = try await ProductionMovieFixture.deliver(
            in: project, sceneID: scene.id, shotID: shot.id, frames: 9, dialogue: secondDialogue
        )
        second.runName = "secret-beta-run"
        second.runNumber = 2
        second.request.seed = 77409
        second.request.renderModel = .ltx25
        second.execution.queuedAt = first.execution.queuedAt.addingTimeInterval(10)
        second.cost.gpuCost = 0.19
        second.cost.basis = "Estimated execution."
        try project.saveTake(second, sceneID: scene.id)

        let choice = try await project.prepareChoice(sceneID: scene.id, shotID: shot.id, takeID: first.takeID)
        try project.commitChoice(choice)

        let digest1 = try #require(first.completedMovie?.digest)
        let digest2 = try #require(second.completedMovie?.digest)
        return SeededShot(
            root: root, project: project, scene: scene, shot: shot, first: first, second: second,
            firstMovieDigest: digest1, secondMovieDigest: digest2
        )
    }

    func fullCriteria(
        picture: BlindTakeReview.CriterionJudgment = .a,
        motion: BlindTakeReview.CriterionJudgment = .tie,
        identity: BlindTakeReview.CriterionJudgment = .a,
        sound: BlindTakeReview.CriterionJudgment = .b
    ) -> [BlindTakeReview.Criterion: BlindTakeReview.CriterionJudgment] {
        [.picture: picture, .motion: motion, .identity: identity, .sound: sound]
    }

    func verifyReopenedOffscreen(seeded: SeededShot, session: StudioSession) async throws {
        // Reopen in a fresh view on a reopened project; passing swappedForNewReview: false must NOT overwrite
        // the saved swapped assignment or verdict.
        let reopenedProject = try ProductionProject.open(at: seeded.root)
        let reopenedTakes = try reopenedProject.takes(sceneID: seeded.scene.id, shotID: seeded.shot.id)
        let reopenedClock = TakeReviewClock()
        defer { reopenedClock.pause() }
        let reopenedControls = ShotControls(
            content: BlindTakeReviewView(
                session: session,
                project: reopenedProject,
                scene: seeded.scene,
                shot: seeded.shot,
                takes: reopenedTakes,
                initialPair: (seeded.second.takeID, seeded.first.takeID),
                swappedForNewReview: false,
                clock: reopenedClock,
                onClose: {}
            ),
            size: CGSize(width: 980, height: 680)
        )
        defer { reopenedControls.close() }

        try await reopenedControls.requireText("Revealed settings, timings & costs")
        let reopenedText = Self.allAccessibilityText(in: reopenedControls.host)
        #expect(reopenedText.contains("Clip A · Take 2"))
        #expect(reopenedText.contains("Clip B · Take 1"))
        #expect(reopenedText.contains("Usable: Both (Take 2 & Take 1) · Preferred: Clip A (Take 2)"))
    }

    static func playerViews(in view: NSView) -> [AVPlayerView] {
        var found: [AVPlayerView] = []
        if let player = view as? AVPlayerView { found.append(player) }
        for child in view.subviews {
            found.append(contentsOf: playerViews(in: child))
        }
        return found
    }

    static func allAccessibilityText(in root: NSView) -> String {
        root.layoutSubtreeIfNeeded()
        var parts: [String] = []
        func visit(_ element: AnyObject) {
            if let label = element.accessibilityLabel?(), !label.isEmpty {
                parts.append(label)
            }
            if let title = element.accessibilityTitle?(), !title.isEmpty {
                parts.append(title)
            }
            let rawValue: Any? = element.accessibilityValue?()
            if let value = rawValue as? String, !value.isEmpty {
                parts.append(value)
            }
            for child in element.accessibilityChildren?() ?? [] {
                visit(child as AnyObject)
            }
        }
        visit(root)
        return parts.joined(separator: "\n")
    }
}
