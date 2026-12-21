import AVFoundation
import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

@MainActor
@Suite("Editorial review screening and assistant", .serialized)
struct EditorialReviewScreeningTests {
    private struct ScreeningSetup {
        let root: URL
        let project: ProductionProject
        let scene: PrevisScene
        let shot: Shot
        let chosen: TakeRecord
        let initialCut: SceneCut
        let cropAlt: EditorialAlternative
        let voAlt: EditorialAlternative
        let note1: EditorialReviewNote
        let note2: EditorialReviewNote
        let note3: EditorialReviewNote
        let closeUpCrop: SceneCrop
        let chosenURL: URL
        let chosenDigestBefore: String
        let takeCountBefore: Int
    }

    /// Implements the ROADMAP Film 08 (PR #366) screening test:
    /// Open yesterday's cut, jump to a visible seam, compare two framings over identical dialogue,
    /// accept the close-up, dismiss a proposed take swap, try the closing voiceover without committing it,
    /// reopen and verify only approved frames changed, sound and duration match, and no render ran.
    @Test func screeningTestAcceptCloseUpDismissSwapAndAuditionVoiceoverWithoutRender() async throws {
        let s = try await makeScreeningSetup()
        defer { try? FileManager.default.removeItem(at: s.root) }

        let engine = try await EditorialReviewEngine.open(project: s.project, scene: s.scene)
        defer { engine.tearDown() }

        await engine.selectNote(s.note1.id)
        #expect(engine.activeWindow == 1 ..< 8)

        let sceneBeforeAudition = try Data(contentsOf: s.project.editURL(for: s.scene.id))
        await engine.selectAlternative(s.cropAlt.id, in: s.note1.id)
        #expect(engine.activeCropAudition?.crop == s.closeUpCrop)
        #expect(try Data(contentsOf: s.project.editURL(for: s.scene.id)) == sceneBeforeAudition)

        try await engine.accept(alternativeID: s.cropAlt.id, in: s.note1.id)
        try engine.dismiss(noteID: s.note2.id)

        let sceneBeforeVO = try Data(contentsOf: s.project.editURL(for: s.scene.id))
        await engine.selectAlternative(s.voAlt.id, in: s.note3.id)
        #expect(engine.activeAudioAudition?.relativeAudioPath == "auditions/closing-vo.wav")
        #expect(engine.audioPlayer != nil && engine.player.isMuted)
        #expect(try Data(contentsOf: s.project.editURL(for: s.scene.id)) == sceneBeforeVO)

        try await assertReopenedScreeningResult(s)
    }

    @Test func staleCutDetectionExplainsChangesAndRefusesApplyingOldNote() async throws {
        let f = try await RepeatedTakeReviewFixture.make()
        defer { try? FileManager.default.removeItem(at: f.root) }

        let engine = try await EditorialReviewEngine.open(project: f.project, scene: f.scene)
        defer { engine.tearDown() }

        let note2 = try #require(engine.session.notes.first(where: { $0.placementID == f.p2 }))
        let trimAlt = EditorialAlternative.trimAudition(.init(
            id: UUID(), label: "Extend P2", placementID: f.p2, inFrame: 0, outFrameExclusive: 3
        ))
        var session = engine.session
        let idx = try #require(session.notes.firstIndex(where: { $0.id == note2.id }))
        session.notes[idx].alternatives.append(trimAlt)
        try await engine.replaceSession(session)

        let current = try f.project.edit(for: f.scene.id)
        var moved = current
        try moved.trim(f.p2, first: 0, last: 1, frameCount: 9)
        try f.project.saveEdit(moved, replacing: current, for: f.scene.id)

        let reopened = try await EditorialReviewEngine.open(project: f.project, scene: f.scene)
        defer { reopened.tearDown() }

        #expect(reopened.drift.isStale)
        #expect(reopened.drift.changes.contains { $0.contains("1–2") && $0.contains("0–1") })
        #expect(reopened.staleness(for: reopened.session.notes[idx]).isStale)

        let diskBeforeRefusal = try Data(contentsOf: f.project.editURL(for: f.scene.id))
        await #expect(throws: StudioError.self) {
            try await reopened.accept(alternativeID: trimAlt.id, in: note2.id)
        }
        #expect(try Data(contentsOf: f.project.editURL(for: f.scene.id)) == diskBeforeRefusal)

        try reopened.revise(noteID: note2.id, text: "Recheck trim after CLI edit.")
        if case let .revised(text, _) = reopened.session.notes[idx].decision {
            #expect(text == "Recheck trim after CLI edit.")
        } else {
            Issue.record("Expected revised decision.")
        }

        try await reopened.acknowledgeCutChanges()
        #expect(!reopened.drift.isStale)
    }

    @Test func acceptingOneNoteKeepsAnotherNoteStaleAfterItsPlacementWasEditedElsewhere() async throws {
        let f = try await RepeatedTakeReviewFixture.make()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let engine = try await EditorialReviewEngine.open(project: f.project, scene: f.scene)
        defer { engine.tearDown() }

        var session = engine.session
        let first = try #require(session.notes.firstIndex(where: { $0.placementID == f.p1 }))
        let second = try #require(session.notes.firstIndex(where: { $0.placementID == f.p2 }))
        let shortenP1 = EditorialAlternative.trimAudition(.init(
            id: UUID(), label: "Leave P1 early", placementID: f.p1, inFrame: 2, outFrameExclusive: 4
        ))
        let oldP2Trim = EditorialAlternative.trimAudition(.init(
            id: UUID(), label: "Only frame 1 of P2", placementID: f.p2, inFrame: 1, outFrameExclusive: 2
        ))
        session.notes[first].alternatives.append(shortenP1)
        session.notes[second].alternatives.append(oldP2Trim)
        try await engine.replaceSession(session)

        // Someone opens P2 up to source frames 0–2 outside the review. The note's frames 1–2 are still inside.
        let reviewed = try f.project.edit(for: f.scene.id)
        var widened = reviewed
        try widened.trim(f.p2, first: 0, last: 2, frameCount: 9)
        try f.project.saveEdit(widened, replacing: reviewed, for: f.scene.id)

        try await engine.accept(alternativeID: shortenP1.id, in: session.notes[first].id)
        #expect(engine.cutRows.map(\.outFrameExclusive) == [4, 3])

        // The P2 note was never rechecked: it stays stale, the change stays listed, and its old trim is refused.
        #expect(engine.staleness(for: engine.session.notes[second]).isStale)
        #expect(engine.drift.isStale && engine.drift.changes.contains { $0.contains("1–2") && $0.contains("0–2") })
        let disk = try Data(contentsOf: f.project.editURL(for: f.scene.id))
        await #expect(throws: StudioError.self) {
            try await engine.accept(alternativeID: oldP2Trim.id, in: session.notes[second].id)
        }
        #expect(try Data(contentsOf: f.project.editURL(for: f.scene.id)) == disk)
    }

    @Test func aCropThatSplitsAPlacementLeavesOtherNotesAndOldTrimsOffItsParts() async throws {
        let s = try await makeScreeningSetup()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let engine = try await EditorialReviewEngine.open(project: s.project, scene: s.scene)
        defer { engine.tearDown() }
        let placementID = try #require(s.note1.placementID)

        // Both trims were written for the whole nine-frame placement, before the crop on frames 3–5 split it.
        let trimWhole = EditorialAlternative.trimAudition(.init(
            id: UUID(), label: "Drop the last frame", placementID: placementID, inFrame: 0, outFrameExclusive: 8
        ))
        let trimTail = EditorialAlternative.trimAudition(.init(
            id: UUID(), label: "Keep only the tail", placementID: placementID, inFrame: 6, outFrameExclusive: 9
        ))
        var session = engine.session
        session.notes[0].alternatives.append(trimWhole)
        let tailNote = EditorialReviewNote(
            id: UUID(), ordinal: 4, title: "Frame 7", body: "One frame in what becomes the tail.",
            placementID: placementID, shotID: s.shot.id, expectedTakeID: s.chosen.id.uuidString,
            timelineStartFrame: 7, timelineEndFrameExclusive: 8, contextBeforeFrames: 0, contextAfterFrames: 0,
            sourceStartFrame: 7, sourceEndFrameExclusive: 8, alternatives: [trimTail], decision: .pending,
            baselineRevision: session.baseline.revision
        )
        session.notes.append(tailNote)
        try await engine.replaceSession(session)

        try await engine.accept(alternativeID: s.cropAlt.id, in: s.note1.id)
        #expect(engine.cutRows.map(\.inFrame) == [0, 3, 6])
        let split = try Data(contentsOf: s.project.editURL(for: s.scene.id))

        // The other note still names the original placement, now only the head, so it is stale and its trim
        // cannot turn the head into a second copy of the tail.
        let kept = try #require(engine.session.notes.first(where: { $0.id == tailNote.id }))
        #expect(kept.placementID == placementID && engine.staleness(for: kept).isStale)
        await #expect(throws: StudioError.self) {
            try await engine.accept(alternativeID: trimTail.id, in: tailNote.id)
        }
        // The accepted note moved to the cropped part; its older whole-placement trim is refused there too.
        try engine.reopen(noteID: s.note1.id)
        await #expect(throws: StudioError.self) {
            try await engine.accept(alternativeID: trimWhole.id, in: s.note1.id)
        }
        #expect(try Data(contentsOf: s.project.editURL(for: s.scene.id)) == split)
    }

    @Test func acknowledgingCutChangesKeepsANoteStaleWhenItsPlacementWasRemoved() async throws {
        let f = try await RepeatedTakeReviewFixture.make()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let engine = try await EditorialReviewEngine.open(project: f.project, scene: f.scene)
        defer { engine.tearDown() }
        let orphan = try #require(engine.session.notes.first(where: { $0.placementID == f.p2 }))
        let swap = try #require(orphan.alternatives.first { if case .unusedTake = $0 { true } else { false } })

        // P2 is deleted from the cut outside the review; P1 still uses the same shot and take.
        let reviewed = try f.project.edit(for: f.scene.id)
        try f.project.updatePlacements(
            for: f.scene.id, edit: reviewed, placements: reviewed.placements.filter { $0.placementID == f.p1 }
        )
        try await engine.acknowledgeCutChanges()
        #expect(!engine.drift.isStale)

        let after = try #require(engine.session.notes.first(where: { $0.id == orphan.id }))
        #expect(engine.staleness(for: after).isStale)
        await #expect(throws: StudioError.self) {
            try await engine.accept(alternativeID: swap.id, in: orphan.id)
        }
        #expect(try f.project.edit(for: f.scene.id).chosenTakeByShot[f.shot.id] == f.take1.id.uuidString)
    }

    @Test func onRequestAssistantReviewDistinguishesProposedRepairsAndNeverStartsARender() async throws {
        let f = try await RepeatedTakeReviewFixture.make()
        defer { try? FileManager.default.removeItem(at: f.root) }

        let edit = try f.project.edit(for: f.scene.id)
        let cut = try await f.project.resolveCut(scene: f.scene, edit: edit)
        let savedBefore = try Data(contentsOf: f.project.editURL(for: f.scene.id))
        let takesBefore = try f.project.takeIDs(sceneID: f.scene.id, shotID: f.shot.id)

        let client = ReviewAssistantStub(validUnusedTakeID: f.take2.id.uuidString)
        let generated = try await EditorialReviewAssistant.reviewCut(
            project: f.project,
            scene: f.scene,
            edit: edit,
            cut: cut,
            focusNote: "Check the repeated cut seam.",
            contextFrames: 1,
            using: ResolvedEndpoint(client: client)
        )

        // An OpenAI endpoint sends this schema with strict output, which refuses any declared property that is
        // not required; the stub answers as such an endpoint does, every field present and null where unused.
        let schema = try #require(await client.schema)
        expectStrictObjects(schema)
        let promptText = await client.promptText
        #expect(promptText.contains(f.p1.uuidString) && promptText.contains(f.p2.uuidString))
        #expect(promptText.contains(f.take2.id.uuidString) && promptText.contains("Check the repeated cut seam."))
        #expect(generated.notes.count == 2)
        #expect(generated.notes[0].alternatives.count == 2)

        let note2 = generated.notes[1]
        #expect(note2.hasProposedRepair && note2.statusLabel == "Proposed repair")
        let repairAlt = try #require(note2.alternatives.first { $0.requiresRender })

        try f.project.saveEditorialReview(generated, for: f.scene.id)
        let engine = try await EditorialReviewEngine.open(project: f.project, scene: f.scene)
        defer { engine.tearDown() }

        await #expect(throws: StudioError.self) {
            try await engine.accept(alternativeID: repairAlt.id, in: note2.id)
        }
        await engine.selectAlternative(repairAlt.id, in: note2.id)
        #expect(engine.activeSourceLabel.contains("Proposed repair"))
        #expect(try Data(contentsOf: f.project.editURL(for: f.scene.id)) == savedBefore)
        #expect(try f.project.takeIDs(sceneID: f.scene.id, shotID: f.shot.id) == takesBefore)

        if case let .proposedRepair(repair) = repairAlt {
            let costText = TakeRepair.priceBasis(
                attempts: [f.take1, f.take2],
                parent: f.take1,
                operation: repair.operation,
                frames: repair.sourceRange,
                quote: nil
            )
            #expect(!costText.isEmpty)
        }
    }

    @Test func auditionVoiceStartsAtItsCueDuringPlaybackAndStopsAfterItsDuration() async throws {
        let s = try await makeScreeningSetup()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let engine = try await EditorialReviewEngine.open(project: s.project, scene: s.scene)
        defer { engine.tearDown() }

        // The line enters two frames after the note's window opens and lasts two frames of a five-frame window.
        let lateLine = EditorialAlternative.audioAudition(.init(
            id: UUID(), label: "Late line", relativeAudioPath: "auditions/closing-vo.wav",
            timelineStartFrame: 6, durationFrames: 2, muteCutAudio: false
        ))
        var session = engine.session
        let index = try #require(session.notes.firstIndex(where: { $0.id == s.note3.id }))
        session.notes[index].alternatives.append(lateLine)
        try await engine.replaceSession(session)

        await engine.selectAlternative(lateLine.id, in: s.note3.id)
        let voice = try #require(engine.audioPlayer)
        #expect(engine.activeWindow == 4 ..< 9)
        engine.play()
        #expect(engine.playing && voice.rate == 0)
        engine.handlePlaybackTime(TakeReviewTiming.shotTime(5))
        #expect(voice.rate == 0)
        engine.handlePlaybackTime(TakeReviewTiming.shotTime(6))
        #expect(voice.rate == 1)
        engine.handlePlaybackTime(TakeReviewTiming.shotTime(7))
        #expect(voice.rate == 1)
        engine.handlePlaybackTime(TakeReviewTiming.shotTime(8))
        #expect(engine.playing && voice.rate == 0)

        // Looping back before the cue silences it again until playback reaches the cue once more.
        engine.toggleLooping()
        engine.handlePlaybackTime(TakeReviewTiming.shotTime(6))
        #expect(voice.rate == 1)
        engine.handlePlaybackTime(TakeReviewTiming.shotTime(9))
        #expect(engine.playing && engine.currentFrame == 4 && voice.rate == 0)
    }

    private func expectStrictObjects(_ value: JSONValue) {
        if let object = value.objectValue {
            if object["type"]?.stringValue == "object" {
                #expect(object["additionalProperties"] == .bool(false))
                let required = Set(object["required"]?.arrayValue?.compactMap(\.stringValue) ?? [])
                #expect(required == Set(object["properties"]?.objectValue?.keys ?? []))
            }
            for (_, child) in object.pairs {
                expectStrictObjects(child)
            }
        } else if let array = value.arrayValue {
            for child in array {
                expectStrictObjects(child)
            }
        }
    }

    private func makeScreeningSetup() async throws -> ScreeningSetup {
        let root = temporaryTestDirectory()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var project = try ProductionProject.create(at: root, name: "Screening Cut")
        let scene = try project.createScene(named: "The Seam")
        let shot = try #require(scene.shots.first)

        var chosen = try await ProductionMovieFixture.deliver(
            in: project, sceneID: scene.id, shotID: shot.id, frames: 9, dialogue: true
        )
        chosen.runName = "Original wide"
        try project.saveTake(chosen, sceneID: scene.id)

        var alternate = try await ProductionMovieFixture.deliver(
            in: project, sceneID: scene.id, shotID: shot.id, frames: 9, dialogue: true
        )
        alternate.runName = "Alternate performance"
        try project.saveTake(alternate, sceneID: scene.id)

        let choice = try await project.prepareChoice(sceneID: scene.id, shotID: shot.id, takeID: chosen.id)
        try project.commitChoice(choice)
        try project.addToScene(shotID: shot.id, sceneID: scene.id)

        let auditionsDir = root.appendingPathComponent("auditions", isDirectory: true)
        try FileManager.default.createDirectory(at: auditionsDir, withIntermediateDirectories: true)
        try Self.writeSilentWAV(to: auditionsDir.appendingPathComponent("closing-vo.wav"), framesAt24FPS: 4)

        let initialEdit = try project.edit(for: scene.id)
        let initialCut = try await project.resolveCut(scene: scene, edit: initialEdit)
        let placementID = try #require(initialEdit.placements.first?.placementID)
        let baseline = try EditorialReviewBaseline.capture(edit: initialEdit, cut: initialCut, scene: scene)
        let chosenURL = try project.reviewMovieURL(
            #require(chosen.completedMovie), sceneID: scene.id, shotID: shot.id, takeID: chosen.id
        )
        let closeUpCrop = SceneCrop.centered(zoom: 1.5)
        let cropAlt = EditorialAlternative.cropAudition(.init(
            id: UUID(), label: "Tighter close-up", placementID: placementID,
            sourceStartFrame: 3, sourceEndFrameExclusive: 6, crop: closeUpCrop
        ))
        let swapAlt = EditorialAlternative.unusedTake(.init(
            id: UUID(), label: "Alternate performance", shotID: shot.id, takeID: alternate.id,
            sourceStartFrame: 0, sourceEndFrameExclusive: 9
        ))
        let voAlt = EditorialAlternative.audioAudition(.init(
            id: UUID(), label: "With closing voiceover", relativeAudioPath: "auditions/closing-vo.wav",
            timelineStartFrame: 5, durationFrames: 4, muteCutAudio: true
        ))
        let note1 = EditorialReviewNote(
            id: UUID(), ordinal: 1, title: "Visible seam",
            body: "Tighter crop covers the seam on frames 3–5 over identical dialogue.",
            placementID: placementID, shotID: shot.id, expectedTakeID: chosen.id.uuidString,
            timelineStartFrame: 3, timelineEndFrameExclusive: 6, contextBeforeFrames: 2, contextAfterFrames: 2,
            sourceStartFrame: 3, sourceEndFrameExclusive: 6, alternatives: [cropAlt], decision: .pending,
            baselineRevision: baseline.revision
        )
        let note2 = EditorialReviewNote(
            id: UUID(), ordinal: 2, title: "Alternate reading",
            body: "Compare the unused take before deciding.",
            placementID: placementID, shotID: shot.id, expectedTakeID: chosen.id.uuidString,
            timelineStartFrame: 0, timelineEndFrameExclusive: 9, contextBeforeFrames: 0, contextAfterFrames: 0,
            sourceStartFrame: 0, sourceEndFrameExclusive: 9, alternatives: [swapAlt], decision: .pending,
            baselineRevision: baseline.revision
        )
        let note3 = EditorialReviewNote(
            id: UUID(), ordinal: 3, title: "Closing voiceover",
            body: "Try the closing voiceover over the final frames without committing it.",
            placementID: placementID, shotID: shot.id, expectedTakeID: chosen.id.uuidString,
            timelineStartFrame: 5, timelineEndFrameExclusive: 9, contextBeforeFrames: 1, contextAfterFrames: 0,
            sourceStartFrame: 5, sourceEndFrameExclusive: 9, alternatives: [voAlt], decision: .pending,
            baselineRevision: baseline.revision
        )
        let review = EditorialReviewSession(
            sessionID: UUID(), sceneID: scene.id, title: "Overnight review",
            summary: "Three notes on yesterday’s cut.", createdAt: Date(), updatedAt: Date(),
            baseline: baseline, notes: [note1, note2, note3]
        )
        try project.saveEditorialReview(review, for: scene.id)
        return try ScreeningSetup(
            root: root, project: project, scene: scene, shot: shot, chosen: chosen, initialCut: initialCut,
            cropAlt: cropAlt, voAlt: voAlt, note1: note1, note2: note2, note3: note3, closeUpCrop: closeUpCrop,
            chosenURL: chosenURL, chosenDigestBefore: RunArtifacts.sha256(of: chosenURL),
            takeCountBefore: project.takeIDs(sceneID: scene.id, shotID: shot.id).count
        )
    }

    private func assertReopenedScreeningResult(_ s: ScreeningSetup) async throws {
        let reopened = try ProductionProject.open(at: s.root)
        let reopenedScene = try #require(reopened.scenes.first(where: { $0.id == s.scene.id }))
        let reopenedEdit = try reopened.edit(for: s.scene.id)
        let reopenedCut = try await reopened.resolveCut(scene: reopenedScene, edit: reopenedEdit)

        #expect(reopenedEdit.placements.count == 3)
        #expect(reopenedCut.placements.map(\.inFrame) == [0, 3, 6])
        #expect(reopenedCut.placements.map(\.outFrameExclusive) == [3, 6, 9])
        #expect(reopenedCut.placements.map(\.crop) == [nil, s.closeUpCrop, nil])
        #expect(reopenedCut.duration == s.initialCut.duration)
        #expect(reopenedEdit.chosenTakeByShot[s.shot.id] == s.chosen.id.uuidString)

        let item = try await SceneMovie.playerItem(reopenedCut)
        let audioTrack = try #require(try await item.asset.loadTracks(withMediaType: .audio).first)
        #expect(try await audioTrack.load(.timeRange).duration == s.initialCut.duration)
        let instructions = try #require(item.videoComposition?.instructions as? [AVVideoCompositionInstruction])
        #expect(instructions.count == 3)
        var t0 = CGAffineTransform.identity, t1 = CGAffineTransform.identity, t2 = CGAffineTransform.identity
        instructions[0].layerInstructions.first?
            .getTransformRamp(for: instructions[0].timeRange.start, start: &t0, end: nil, timeRange: nil)
        instructions[1].layerInstructions.first?
            .getTransformRamp(for: instructions[1].timeRange.start, start: &t1, end: nil, timeRange: nil)
        instructions[2].layerInstructions.first?
            .getTransformRamp(for: instructions[2].timeRange.start, start: &t2, end: nil, timeRange: nil)
        #expect(t0 == t2 && t1 != t0)

        #expect(try RunArtifacts.sha256(of: s.chosenURL) == s.chosenDigestBefore)
        #expect(try reopened.takeIDs(sceneID: s.scene.id, shotID: s.shot.id).count == s.takeCountBefore)
        let savedReview = try reopened.editorialReview(for: s.scene.id)
        let reopenedReview = try #require(savedReview)
        if case .accepted = reopenedReview.notes[0].decision {} else { Issue.record("Expected Note 1 accepted.") }
        if case .dismissed = reopenedReview.notes[1].decision {} else { Issue.record("Expected Note 2 dismissed.") }
        if case .pending = reopenedReview.notes[2].decision {} else { Issue.record("Expected Note 3 pending.") }
    }

    private static func writeSilentWAV(to url: URL, framesAt24FPS: Int) throws {
        let sampleRate: UInt32 = 48000
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let sampleCount = Int(Double(framesAt24FPS) / 24.0 * Double(sampleRate))
        let dataSize = UInt32(sampleCount * Int(channels) * Int(bitsPerSample / 8))
        let chunkSize = UInt32(36) + dataSize
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)

        var wav = Data()
        wav.append(contentsOf: "RIFF".utf8)
        wav.append(contentsOf: withUnsafeBytes(of: chunkSize.littleEndian) { Array($0) })
        wav.append(contentsOf: "WAVEfmt ".utf8)
        wav.append(contentsOf: withUnsafeBytes(of: UInt32(16).littleEndian) { Array($0) })
        wav.append(contentsOf: withUnsafeBytes(of: UInt16(1).littleEndian) { Array($0) })
        wav.append(contentsOf: withUnsafeBytes(of: channels.littleEndian) { Array($0) })
        wav.append(contentsOf: withUnsafeBytes(of: sampleRate.littleEndian) { Array($0) })
        wav.append(contentsOf: withUnsafeBytes(of: byteRate.littleEndian) { Array($0) })
        wav.append(contentsOf: withUnsafeBytes(of: blockAlign.littleEndian) { Array($0) })
        wav.append(contentsOf: withUnsafeBytes(of: bitsPerSample.littleEndian) { Array($0) })
        wav.append(contentsOf: "data".utf8)
        wav.append(contentsOf: withUnsafeBytes(of: dataSize.littleEndian) { Array($0) })
        wav.append(Data(count: Int(dataSize)))
        try wav.write(to: url)
    }
}

private actor ReviewAssistantStub: ModelClient {
    nonisolated let requestedModel = "editorial-review-fixture"
    let validUnusedTakeID: String
    private(set) var promptText = ""
    private(set) var schema: JSONValue?

    init(validUnusedTakeID: String) {
        self.validUnusedTakeID = validUnusedTakeID
    }

    func request(
        instructions: String, messages: [ChatMessage], output: OutputRequest, settings: RequestSettings,
        onPartialText: (@Sendable (String) async -> Void)?
    ) async throws -> ModelReply {
        #expect(output.name == "EditorialCutReview")
        schema = output.schema
        promptText = messages.flatMap(\.content).compactMap {
            if case let .text(text) = $0 { return text }
            return nil
        }.joined(separator: "\n")
        let invalidTake = "00000000-0000-0000-0000-000000000000"
        let unused = """
        "inFrame": null, "outFrameExclusive": null, "cropX": null, "cropY": null, "cropWidth": null, \
        "cropHeight": null, "repairOperation": null, "repairChange": null
        """
        return ModelReply(text: """
        {
          "summary": "Check the repeated cut seam and compare the unused take before rendering any repair.",
          "notes": [
            {
              "placementIndex": 0,
              "title": "Compare alternate take or tighter crop",
              "body": "Compare the unused take or audition a tighter crop on the middle frames.",
              "startOffsetFrames": 1,
              "endOffsetFrames": 3,
              "alternatives": [
                {"kind": "unused_take", "label": "Try T2 alternate", "takeID": "\(validUnusedTakeID)", \(unused)},
                {"kind": "unused_take", "label": "Invalid take should drop", "takeID": "\(invalidTake)", \(unused)},
                {
                  "kind": "crop", "label": "Tighter framing", "takeID": null,
                  "inFrame": null, "outFrameExclusive": null,
                  "cropX": 0.1, "cropY": 0.1, "cropWidth": 0.8, "cropHeight": 0.8,
                  "repairOperation": null, "repairChange": null
                }
              ]
            },
            {
              "placementIndex": 1,
              "title": "Fix prop jump on second appearance",
              "body": "If the unused take does not solve it, mark frames 1–2 for a region repair.",
              "startOffsetFrames": null,
              "endOffsetFrames": null,
              "alternatives": [
                {
                  "kind": "repair", "label": "Region repair on frames 1–2", "takeID": null,
                  "inFrame": null, "outFrameExclusive": null,
                  "cropX": null, "cropY": null, "cropWidth": null, "cropHeight": null,
                  "repairOperation": "region",
                  "repairChange": "Keep the hand steady on the handle."
                }
              ]
            }
          ]
        }
        """, servedModel: requestedModel)
    }
}
