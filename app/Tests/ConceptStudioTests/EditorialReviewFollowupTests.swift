import AVFoundation
@testable import ConceptStudio
import Foundation
import PrevisCore
import Testing

@MainActor
@Suite("Editorial review after closing and after edits made elsewhere", .serialized)
struct EditorialReviewFollowupTests {
    @Test func closingReviewDropsAComparisonThatWasStillLoading() async throws {
        let f = try await RepeatedTakeReviewFixture.make()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let engine = try await EditorialReviewEngine.open(project: f.project, scene: f.scene, contextFrames: 1)
        var session = engine.session
        let index = try #require(session.notes.firstIndex(where: { $0.placementID == f.p1 }))
        let note = session.notes[index]
        let tighter = EditorialAlternative.cropAudition(.init(
            id: UUID(), label: "Tighter", placementID: f.p1, sourceStartFrame: nil, sourceEndFrameExclusive: nil,
            crop: .centered(zoom: 1.5)
        ))
        session.notes[index].alternatives.append(tighter)
        try await engine.replaceSession(session)

        // The comparison starts building its composition; the director clicks Done before it is ready.
        let started = engine.selectionGeneration
        let audition = Task { await engine.selectAlternative(tighter.id, in: note.id, autoplay: true) }
        while engine.selectionGeneration == started {
            await Task.yield()
        }
        #expect(engine.activeCropAudition == nil, "The audition must still be loading for this to test anything.")
        engine.tearDown()
        await audition.value

        #expect(engine.player.currentItem == nil && !engine.playing && engine.player.rate == 0)
        #expect(engine.activeCropAudition == nil)

        // Nothing selected after closing reaches the player either.
        await engine.selectNote(note.id, autoplay: true)
        #expect(engine.player.currentItem == nil && !engine.playing)
    }

    @Test func anAlternateTakeReadsOutTimeOnItsOwnClock() async throws {
        let f = try await RepeatedTakeReviewFixture.make()
        defer { try? FileManager.default.removeItem(at: f.root) }
        // The unused take is recorded as 36 frames at 30 fps: its frame 30 starts one second in.
        var alternate = f.take2
        let delivered = try #require(alternate.completedMovie), measured = try #require(delivered.media)
        alternate.outputs = [TakeOutput(
            server: delivered.server, role: delivered.role, relativePath: delivered.relativePath,
            format: delivered.format, byteCount: delivered.byteCount, digest: delivered.digest,
            downloadedAt: delivered.downloadedAt,
            media: TakeMedia(
                startSeconds: 0, frameCount: 36, frameRateNumerator: 30, frameRateDenominator: 1,
                durationSeconds: 36.0 / 30, presentationTimes: (0 ..< 36).map { Double($0) / 30 },
                width: measured.width, height: measured.height, audioTracks: measured.audioTracks
            )
        )]
        try f.project.saveTake(alternate, sceneID: f.scene.id)

        let engine = try await EditorialReviewEngine.open(project: f.project, scene: f.scene)
        defer { engine.tearDown() }
        let note = try #require(engine.session.notes.first(where: { $0.placementID == f.p2 }))
        let compare = try #require(note.alternatives.first { if case .unusedTake = $0 { true } else { false } })
        await engine.selectAlternative(compare.id, in: note.id)

        #expect(engine.timecode(ofFrame: 29) == "00:00.29")
        #expect(engine.timecode(ofFrame: 30) == "00:01.00")
        #expect(engine.timecode(ofFrame: 36) == "00:01.06")

        // Back in the cut, frame 30 is a 24 fps timeline frame again.
        await engine.selectNote(note.id)
        #expect(engine.timecode(ofFrame: 30) == "00:01.06")
    }

    @Test func notesFollowAnEditMadeElsewhereAndAcknowledgingKeepsEachOnItsMoment() async throws {
        let f = try await RepeatedTakeReviewFixture.make()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let engine = try await EditorialReviewEngine.open(project: f.project, scene: f.scene, contextFrames: 0)
        defer { engine.tearDown() }

        // P1 plays source 2–5 at timeline 0–3 and P2 plays source 1–2 at timeline 4–5.
        var session = engine.session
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
        let kept = moment("Frame 4 of P1", placement: f.p1, source: 4, timeline: 2)
        let cutAway = moment("Frame 2 of P1", placement: f.p1, source: 2, timeline: 0)
        var later = moment("Last frame of P2", placement: f.p2, source: 2, timeline: 5)
        later.alternatives = [.audioAudition(.init(
            id: UUID(), label: "Line over that frame", relativeAudioPath: "auditions/line.wav",
            timelineStartFrame: 5, durationFrames: 1, muteCutAudio: false
        ))]
        session.notes += [kept, cutAway, later]
        try await engine.replaceSession(session)

        // Another editor drops P1's first frame: P1 now plays source 3–5 at timeline 0–2, P2 at timeline 3–4.
        let reviewed = try f.project.edit(for: f.scene.id)
        var outside = reviewed
        try outside.trim(f.p1, first: 3, last: 5, frameCount: 9)
        try f.project.saveEdit(outside, replacing: reviewed, for: f.scene.id)
        try await engine.reloadFromDisk()

        // Before the director acknowledges anything, each note plays where the cut now shows its frame.
        await engine.selectNote(kept.id)
        #expect(engine.activeWindow == 1 ..< 2)
        await engine.selectNote(later.id)
        #expect(engine.activeWindow == 4 ..< 5)
        #expect(engine.located(later).alternatives.first.flatMap(Self.cue) == 4)
        // The stored notes are untouched, so the change is still there to inspect.
        #expect(engine.session.notes.first { $0.id == kept.id } == kept && engine.drift.isStale)

        try await engine.acknowledgeCutChanges()
        func saved(_ note: EditorialReviewNote) throws -> EditorialReviewNote {
            try #require(engine.session.notes.first { $0.id == note.id })
        }
        // The note on one frame is still on that frame, not on the whole placement.
        #expect(try saved(kept).sourceRange == 4 ..< 5 && saved(kept).timelineRange == 1 ..< 2)
        #expect(try !engine.staleness(for: saved(kept)).isStale)
        #expect(try saved(later).timelineRange == 4 ..< 5 && saved(later).alternatives.first.flatMap(Self.cue) == 4)
        // The frame the other note marked is no longer in the cut: it is not moved onto frames it never named.
        #expect(try saved(cutAway).sourceRange == 2 ..< 3 && engine.staleness(for: saved(cutAway)).isStale)
        // A note on a whole placement still covers the whole placement.
        let whole = try #require(engine.session.notes.first { $0.placementID == f.p1 && $0.title != kept.title
                && $0.title != cutAway.title
        })
        #expect(whole.sourceRange == 3 ..< 6 && whole.timelineRange == 0 ..< 3)
    }

    private static func cue(_ alternative: EditorialAlternative) -> Int? {
        if case let .audioAudition(audio) = alternative { return audio.timelineStartFrame }
        return nil
    }
}
