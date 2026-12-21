import AppKit
import AVKit
@testable import ConceptStudio
import Foundation
import PrevisCore
import SwiftUI
import Testing

@MainActor
@Suite("Editorial review playback and re-anchoring", .serialized)
struct EditorialReviewPlaybackTests {
    @Test func alternateTakeAtAnotherCadenceSeeksStepsAndStopsOnItsOwnTimestamps() async throws {
        let f = try await RepeatedTakeReviewFixture.make()
        defer { try? FileManager.default.removeItem(at: f.root) }

        let stamps = try recordUnusedTakeAt30fps(f)

        let engine = try await EditorialReviewEngine.open(project: f.project, scene: f.scene, contextFrames: 1)
        defer { engine.tearDown() }
        let note2 = try #require(engine.session.notes.first(where: { $0.placementID == f.p2 }))
        let compare = try #require(note2.alternatives.first {
            if case let .unusedTake(value) = $0 { return value.takeID == f.take2.id }
            return false
        })

        await engine.selectAlternative(compare.id, in: note2.id)
        // P2 plays 1/24–3/24 s of the chosen take: frames 1–3 of the 30 fps one, as choosing it would trim it.
        #expect(engine.activeWindow == 1 ..< 4 && engine.currentFrame == 1)
        #expect(abs(engine.currentTime.seconds - stamps[1]) < 1e-6)

        engine.step(1)
        #expect(engine.currentFrame == 2 && abs(engine.currentTime.seconds - stamps[2]) < 1e-6)
        engine.step(-1)

        engine.play()
        engine.handlePlaybackTime(CMTime(value: 3, timescale: 30))
        #expect(engine.playing && engine.currentFrame == 3)
        // The take ends at 4/30 s; the 24 fps grid would have let the window run on to 4/24 s.
        engine.handlePlaybackTime(CMTime(value: 4, timescale: 30))
        #expect(!engine.playing && engine.currentFrame == 3)
        #expect(abs(engine.currentTime.seconds - stamps[3]) < 1e-6)

        // Back in the cut, frames are on the 24 fps timeline again.
        await engine.selectNote(note2.id)
        #expect(engine.currentTime == TakeReviewTiming.shotTime(engine.activeWindow.lowerBound))
    }

    @Test func refreshingTheCutLeavesTheAlternateTakeAndReturnsToTheNoteOnTheCutClock() async throws {
        let f = try await RepeatedTakeReviewFixture.make()
        defer { try? FileManager.default.removeItem(at: f.root) }
        _ = try recordUnusedTakeAt30fps(f)
        let engine = try await EditorialReviewEngine.open(project: f.project, scene: f.scene, contextFrames: 1)
        defer { engine.tearDown() }
        let note2 = try #require(engine.session.notes.first(where: { $0.placementID == f.p2 }))
        let compare = try #require(note2.alternatives.first { if case .unusedTake = $0 { true } else { false } })
        await engine.selectAlternative(compare.id, in: note2.id)
        #expect(engine.activeAlternativeTakeID == f.take2.id)

        try await engine.reloadFromDisk()
        #expect(engine.activeMode == .noteInCut(noteID: note2.id) && engine.activeAlternativeTakeID == nil)
        #expect(engine.activeWindow == 3 ..< 6)
        // The cut is in the player again, so frames are 24 fps timeline frames, not the take's 30 fps ones.
        engine.scrub(to: 5)
        #expect(engine.currentFrame == 5 && engine.currentTime == TakeReviewTiming.shotTime(5))
    }

    @Test func aSlowAuditionLoadDoesNotOverrideANewerSelection() async throws {
        let f = try await RepeatedTakeReviewFixture.make()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let engine = try await EditorialReviewEngine.open(project: f.project, scene: f.scene, contextFrames: 1)
        defer { engine.tearDown() }
        var session = engine.session
        let index = try #require(session.notes.firstIndex(where: { $0.placementID == f.p1 }))
        let note = session.notes[index]
        let tighter = EditorialAlternative.cropAudition(.init(
            id: UUID(), label: "Tighter", placementID: f.p1, sourceStartFrame: nil, sourceEndFrameExclusive: nil,
            crop: .centered(zoom: 1.5)
        ))
        session.notes[index].alternatives.append(tighter)
        try await engine.replaceSession(session)

        // The audition starts building its composition; the director clicks "In the cut" before it is ready.
        let started = engine.selectionGeneration
        let audition = Task { await engine.selectAlternative(tighter.id, in: note.id, autoplay: true) }
        while engine.selectionGeneration == started {
            await Task.yield()
        }
        #expect(engine.activeCropAudition == nil, "The audition must still be loading for this to test anything.")
        await engine.selectNote(note.id)
        await audition.value

        #expect(engine.activeMode == .noteInCut(noteID: note.id))
        #expect(engine.activeCropAudition == nil && !engine.playing)
    }

    @Test func aCutThatCannotLoadLeavesTheAlternateTakeSelected() async throws {
        let f = try await RepeatedTakeReviewFixture.make()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let engine = try await EditorialReviewEngine.open(project: f.project, scene: f.scene, contextFrames: 1)
        defer { engine.tearDown() }
        let note2 = try #require(engine.session.notes.first(where: { $0.placementID == f.p2 }))
        let compare = try #require(note2.alternatives.first { if case .unusedTake = $0 { true } else { false } })
        await engine.selectAlternative(compare.id, in: note2.id)
        let alternateMode = engine.activeMode, alternateWindow = engine.activeWindow

        // The chosen take's movie goes missing, so the saved cut can no longer be composed.
        try FileManager.default.removeItem(at: f.project.reviewMovieURL(
            #require(f.take1.completedMovie), sceneID: f.scene.id, shotID: f.shot.id, takeID: f.take1.id
        ))
        await engine.selectNote(note2.id, autoplay: true)

        // The alternate take is still what the player holds, so it stays the selection, paused, with the reason.
        #expect(engine.activeMode == alternateMode && engine.activeWindow == alternateWindow)
        #expect(engine.activeAlternativeTakeID == f.take2.id && !engine.playing)
        #expect(engine.lastNotice != nil)
    }

    @Test func anAssistantReviewLandingDuringAcceptDoesNotMarkOneOfItsNotesAccepted() async throws {
        let f = try await RepeatedTakeReviewFixture.make()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let engine = try await EditorialReviewEngine.open(project: f.project, scene: f.scene)
        defer { engine.tearDown() }
        var session = engine.session
        let index = try #require(session.notes.firstIndex(where: { $0.placementID == f.p2 }))
        let widen = EditorialAlternative.trimAudition(.init(
            id: UUID(), label: "Open P2 to frame 0", placementID: f.p2, inFrame: 0, outFrameExclusive: 3
        ))
        session.notes[index].alternatives.append(widen)
        try await engine.replaceSession(session)
        let saved = try Data(contentsOf: f.project.editURL(for: f.scene.id))
        // The review that arrives meanwhile: the same cut, every note new.
        let arriving = try EditorialReviewSession.builtFromCut(
            project: f.project, scene: f.scene, edit: engine.edit, cut: engine.cut
        )

        let accepting = Task { try await engine.accept(alternativeID: widen.id, in: session.notes[index].id) }
        await Task.yield()
        #expect(try Data(contentsOf: f.project.editURL(for: f.scene.id)) == saved, "Accept must still be running.")
        try await engine.replaceSession(arriving)
        try await accepting.value

        // The approved trim is saved; no note of the new review claims it, and the cut shows as moved.
        #expect(engine.cutRows[1].inFrame == 0 && engine.cutRows[1].outFrameExclusive == 3)
        #expect(engine.session.sessionID == arriving.sessionID)
        #expect(engine.session.notes.allSatisfy { $0.decision == .pending })
        #expect(engine.drift.isStale)
    }

    @Test func aProposedRepairIsRefusedOnceItsFramesWereTrimmedOutOfThePlacement() async throws {
        let f = try await RepeatedTakeReviewFixture.make()
        defer { try? FileManager.default.removeItem(at: f.root) }
        // P2 plays source frames 1–2; the repair is proposed on frame 2.
        let repair = EditorialAlternative.ProposedRepair(
            id: UUID(), label: "Steady the hand", placementID: f.p2, shotID: f.shot.id, takeID: f.take1.id,
            operation: .region, sourceStartFrame: 2, sourceEndFrameExclusive: 3,
            change: "Keep the hand steady.", region: nil
        )
        try repair.requireCurrent(in: f.project, sceneID: f.scene.id)

        // Trimming another placement leaves the repair's frames where they were.
        var before = try f.project.edit(for: f.scene.id), after = before
        try after.trim(f.p1, first: 2, last: 3, frameCount: 9)
        try f.project.saveEdit(after, replacing: before, for: f.scene.id)
        try repair.requireCurrent(in: f.project, sceneID: f.scene.id)

        // Trimming P2 down to frame 1 removes the frame the paid repair would render.
        before = after
        try after.trim(f.p2, first: 1, last: 1, frameCount: 9)
        try f.project.saveEdit(after, replacing: before, for: f.scene.id)
        #expect(throws: StudioError.self) {
            try repair.requireCurrent(in: f.project, sceneID: f.scene.id)
        }
    }

    /// Record the unused four-frame take as delivered at 30 fps, as a finished or imported take can be.
    private func recordUnusedTakeAt30fps(_ f: RepeatedTakeReviewFixture) throws -> [Double] {
        var alternate = f.take2
        let delivered = try #require(alternate.completedMovie)
        let measured = try #require(delivered.media)
        let stamps = (0 ..< 4).map { Double($0) / 30 }
        alternate.outputs = [TakeOutput(
            server: delivered.server, role: delivered.role, relativePath: delivered.relativePath,
            format: delivered.format, byteCount: delivered.byteCount, digest: delivered.digest,
            downloadedAt: delivered.downloadedAt,
            media: TakeMedia(
                startSeconds: 0, frameCount: 4, frameRateNumerator: 30, frameRateDenominator: 1,
                durationSeconds: 4.0 / 30, presentationTimes: stamps, width: measured.width,
                height: measured.height, audioTracks: measured.audioTracks
            )
        )]
        try f.project.saveTake(alternate, sceneID: f.scene.id)
        return stamps
    }

    @Test func acceptedTrimSlidesALaterMomentNoteAndLeavesANoteOnTheTrimmedPlacementStale() async throws {
        let f = try await RepeatedTakeReviewFixture.make()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let engine = try await EditorialReviewEngine.open(project: f.project, scene: f.scene, contextFrames: 0)
        defer { engine.tearDown() }

        // P1 plays source 2–5 at timeline 0–3 and P2 plays source 1–2 at timeline 4–5.
        var session = engine.session
        let first = try #require(session.notes.firstIndex(where: { $0.placementID == f.p1 }))
        let shorten = EditorialAlternative.trimAudition(.init(
            id: UUID(), label: "Leave P1 two frames early", placementID: f.p1, inFrame: 2, outFrameExclusive: 4
        ))
        session.notes[first].alternatives.append(shorten)
        func moment(_ title: String, placement: UUID, source: Int, timeline: Int) -> EditorialReviewNote {
            EditorialReviewNote(
                id: UUID(), ordinal: session.notes.count + 1, title: title, body: "One frame inside the placement.",
                placementID: placement, shotID: f.shot.id, expectedTakeID: f.take1.id.uuidString,
                timelineStartFrame: timeline, timelineEndFrameExclusive: timeline + 1,
                contextBeforeFrames: 0, contextAfterFrames: 0,
                sourceStartFrame: source, sourceEndFrameExclusive: source + 1,
                alternatives: [], decision: .pending, baselineRevision: session.baseline.revision
            )
        }
        var later = moment("Last frame of P2", placement: f.p2, source: 2, timeline: 5)
        later.alternatives = [.audioAudition(.init(
            id: UUID(), label: "Line over that frame", relativeAudioPath: "auditions/line.wav",
            timelineStartFrame: 5, durationFrames: 1, muteCutAudio: false
        ))]
        session.notes.append(later)
        let removed = moment("Last frame of P1", placement: f.p1, source: 5, timeline: 3)
        session.notes.append(removed)
        try await engine.replaceSession(session)

        try await engine.accept(alternativeID: shorten.id, in: session.notes[first].id)
        #expect(engine.cutRows[1].timelineStartFrame == 2 && engine.totalCutFrames == 4)

        // P2 was not edited: its moment keeps its source frame and now sits two timeline frames earlier.
        let slid = try #require(engine.session.notes.first(where: { $0.id == later.id }))
        #expect(slid.timelineRange == 3 ..< 4 && slid.sourceRange == 2 ..< 3)
        #expect(!engine.staleness(for: slid).isStale)
        // Its sound audition is cued on the timeline, so the cue moves with the note.
        if case let .audioAudition(line) = try #require(slid.alternatives.first) {
            #expect(line.timelineRange == 3 ..< 4)
        } else {
            Issue.record("Expected the sound audition to stay on the note.")
        }
        await engine.selectNote(later.id)
        #expect(engine.activeWindow == 3 ..< 4)

        // The frame noted on P1 is no longer in the cut, so that note must not pass as current.
        let cutAway = try #require(engine.session.notes.first(where: { $0.id == removed.id }))
        #expect(engine.staleness(for: cutAway).isStale)
    }

    @Test func reviewPictureHasNoPlaybackControlsOfItsOwn() async throws {
        let f = try await RepeatedTakeReviewFixture.make()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let engine = try await EditorialReviewEngine.open(project: f.project, scene: f.scene)
        defer { engine.tearDown() }

        let sheet = EditorialReviewSheet(
            session: makeTestSession(preferences: preferences.defaults), project: f.project, scene: f.scene
        ) {}
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 480, height: 300),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: sheet.playerViewport(engine).frame(width: 480, height: 300))
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()

        // Native transport controls would play and scrub past the engine's review window and audition audio.
        let picture = try #require(Self.playerView(in: host))
        #expect(picture.player === engine.player)
        #expect(picture.controlsStyle == .none)
    }

    private static func playerView(in view: NSView) -> AVPlayerView? {
        if let player = view as? AVPlayerView { return player }
        return view.subviews.lazy.compactMap { playerView(in: $0) }.first
    }
}
