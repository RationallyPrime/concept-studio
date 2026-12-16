import AVFoundation
@testable import ConceptStudio
import Foundation
import PrevisCore
@testable import ShotsMedia
import Testing

@MainActor
@Suite("Rehearsal and take on one clock")
struct TakeRehearsalTests {
    /// A movie that is black except for one white frame.
    private static func write(flash: Int, frames: Int, to url: URL) async throws {
        try await VideoWriter
            .write(to: url, size: PixelSize(width: 128, height: 128), frameCount: frames) { buffer, index in
                CVPixelBufferLockBaseAddress(buffer, [])
                defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
                let base = try #require(CVPixelBufferGetBaseAddress(buffer))
                memset(base, index == flash ? 255 : 0, CVPixelBufferGetBytesPerRow(buffer) * 128)
            }
    }

    private static func isWhite(at frame: Int, in reel: TakeReviewClock.Reel) async throws -> Bool {
        let generator = try AVAssetImageGenerator(asset: AVURLAsset(url: #require(reel.url)))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let image = try await generator.image(at: #require(reel.timing.presentationTime(at: frame))).image
        let bytes = try #require(image.dataProvider?.data as Data?)
        return bytes[image.bytesPerRow * 64 + 64 * image.bitsPerPixel / 8 + 1] > 128
    }

    private func reel(flash: Int, frames: Int, in root: URL, _ name: String) async throws -> TakeReviewClock.Reel {
        let url = root.appendingPathComponent(name)
        try await Self.write(flash: flash, frames: frames, to: url)
        let timing = try await #require(TakeReviewTiming(media: .measure(url)))
        return .init(id: UUID(), url: url, timing: timing)
    }

    /// The take answers the cue seven frames late. 362 frames is the longest H3 shot.
    @Test func aLateCueIsCountedToTheFrameThroughSeekPlaybackAndTheLastFrame() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let take = try await reel(flash: 103, frames: 362, in: root, "take.mp4")
        let rehearsal = try await reel(flash: 96, frames: 362, in: root, "rehearsal.mp4")
        let clock = TakeReviewClock()
        clock.configure([take, rehearsal], plannedFrames: 362)
        defer { clock.pause() }

        clock.check(.init(frame: 96, label: "Ada · sit"))
        #expect(clock.frame == 96 && clock.cueOffset == "on Ada · sit")
        #expect(try await Self.isWhite(at: clock.frame, in: rehearsal))
        #expect(try await !Self.isWhite(at: clock.frame, in: take))
        clock.step(6)
        #expect(try await !Self.isWhite(at: clock.frame, in: take))
        clock.step(1)
        #expect(clock.cueOffset == "7 frames after Ada · sit")
        #expect(try await Self.isWhite(at: clock.frame, in: take))
        #expect(try await !Self.isWhite(at: clock.frame, in: rehearsal))

        clock.scrub(to: 355)
        clock.toggle()
        try #require(await eventually { !clock.playing })
        #expect(clock.frame == 361 && clock.cueOffset == "265 frames after Ada · sit")
        for reel in [take, rehearsal] {
            #expect(reel.timing.presentationTime(at: 361) == reel.timing.timeline.times.last)
        }
        clock.check(.init(frame: 96, label: "Ada · sit"))
        #expect(try await Self.isWhite(at: clock.frame, in: rehearsal))
    }

    @Test func onlyTheRetainedPoseGuideIsCalledSentAndEditsToTheSceneDoNotChangeIt() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let guide = f.root.appendingPathComponent("pose.mp4")
        try await Self.write(flash: 4, frames: f.shot.frameCount, to: guide)
        let input = try f.project.retainTakeInput(
            guide, role: "controlVideo", slot: "controlVideo", sourceID: nil, socket: nil
        )
        var take = f.take(inputs: [input])
        take.cues = f.shot.cues(in: f.scene)
        #expect(take.cues == [.init(frame: 12, label: "Ada · sit", source: .arrival)])

        var (scene, shot) = (f.scene, f.shot)
        scene.revision += 3
        scene.blocking[0].tracks[0].marks[1].time = 0.25
        shot = scene.shots[0]
        let shown = try await f.project.rehearsal(for: take, scene: scene, shot: shot, temporary: f.temporary)
        #expect(shown.source == .submitted(.pose) && shown.cues == take.cues)
        #expect(try RunArtifacts.sha256(of: shown.url) == input.digest)
        // A repair is reviewed against the rehearsal its parent was made from.
        var repair = f.take(inputs: [])
        repair.origin = "repair"
        repair.parentTakeID = take.id
        #expect(ProductionProject.rehearsedTake(for: repair, among: [take, repair]).id == take.id)

        let retained = f.root.appendingPathComponent(input.retainedPath)
        try Data("another movie".utf8).write(to: retained)
        await #expect(throws: StudioError.self) {
            try await f.project.rehearsal(for: take, scene: scene, shot: shot, temporary: f.temporary)
        }
        try FileManager.default.removeItem(at: retained)
        await #expect(throws: StudioError.self) {
            try await f.project.rehearsal(for: take, scene: scene, shot: shot, temporary: f.temporary)
        }
        #expect(!FileManager.default.fileExists(atPath: f.temporary.path), "A lost guide must not be redrawn.")
    }

    @Test func aRebuiltRehearsalSaysSoAndSaysWhenTheBlockingChanged() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let take = f.take(inputs: [])
        let same = try await f.project.rehearsal(for: take, scene: f.scene, shot: f.shot, temporary: f.temporary)
        #expect(same.source == .rebuilt(editedSince: false))
        #expect(same.media.frameCount == f.shot.frameCount && same.cues.map(\.frame) == [12])
        var edited = f.scene
        edited.revision += 1
        let later = try await f.project.rehearsal(for: take, scene: edited, shot: f.shot, temporary: f.temporary)
        #expect(later.source == .rebuilt(editedSince: true))
        // An older take without saved cues never borrows them from blocking it was not made from.
        #expect(ProductionProject.submittedCues(for: take, scene: edited, shot: f.shot).isEmpty)
    }

    /// A four-second hold before a mark at three seconds: the rehearsal sets off at 2.9 s, not at 4 s.
    @Test func aDepartureCueIsWhereTheActorSetsOffWhenTheHoldOverrunsTheNextMark() throws {
        let f = try Fixture()
        defer { f.remove() }
        var scene = f.scene
        scene.shots[0].resize(frames: 124)
        scene.blocking[0].tracks[0].marks[0].hold = 4
        scene.blocking[0].tracks[0].marks[1].time = 3
        scene.blocking[0].tracks[0].marks[1].position = Vec3(2, 0, 0)
        let shot = scene.shots[0]
        #expect(shot.cues(in: scene) == [
            .init(frame: 70, label: "Ada · leaves mark 1", source: .departure),
            .init(frame: 72, label: "Ada · sit", source: .arrival),
        ])
        let evaluator = try ShotEvaluator(scene: scene, shotID: shot.id, catalog: .bundled())
        func x(_ frame: Int) throws -> Double {
            try #require(evaluator.frame(frame).entities.first { $0.id == "ada" }).position.x
        }
        #expect(try x(69) == 0 && x(71) > 0)

        // A time no frame can hold is left out, not converted.
        scene.blocking[0].tracks[0].marks[1].time = 1e300
        scene.shots[0].camera.marks[0].time = -.infinity
        #expect(scene.shots[0].cues(in: scene).map(\.label) == ["Ada · leaves mark 1"])
    }

    /// A line counts only when all its words stand together in one beat.
    @Test(arguments: [
        ("No", ["Nobody moves."], false), ("No", ["Ada says: “No.” She sits."], true),
        ("No.", ["Ada says: “No.”"], true), ("Come in", ["She says: “Come", "in from the rain.”"], false),
        ("Come in", ["She waits.", "She says: “Come\n  in!”"], true), ("it's", ["it's's", "split's"], false),
        ("Já", ["Hann segir: “Jájá.”"], false), ("Já", ["Hann segir: „Já“"], true),
        ("No", ["Ada says: 'No'"], true),
    ])
    func aShortLineIsNotFoundInsideOtherWordsOrAcrossBeats(line: String, beats: [String], sent: Bool) throws {
        let f = try Fixture()
        defer { f.remove() }
        var take = f.take(inputs: [])
        take.request.beats = beats.map { .init(text: $0, frameCount: 22) }
        take.execution.submittedAt = .now
        let cue = TakeCue(frame: 3, label: "Ada", source: .line, line: line)
        let expected = sent ? "the whole line is in the prompt sent." : "this exact line is not in the prompt sent."
        #expect(take.reach(of: cue) == expected)
    }

    /// Take A's guide drew Ben at this mark and B's did not. A cue picked on A must not speak for B.
    @Test func switchingTakesReadsTheOtherTakesOwnMark() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let seen = TakeCue(frame: 12, label: "Ben · sit", source: .arrival, drawn: true)
        var unseen = seen
        unseen.drawn = false
        let input = TakeInput(role: "controlVideo", slot: "controlVideo", digest: "", retainedPath: "pose.mp4")
        let take = f.take(inputs: [input])
        let clock = TakeReviewClock()
        try await clock.configure([reel(flash: 12, frames: 22, in: f.root, "take.mp4")], plannedFrames: 22)
        defer { clock.pause() }
        clock.check(seen)
        func shown(_ cues: [TakeCue]) -> ShotControls {
            ShotControls(content: TakeReviewTransport(
                clock: clock, cues: cues, title: { _ in "Take" }, comparesRehearsal: false, sent: take
            ))
        }
        let other = shown([unseen]), without = shown([])
        defer { other.close(); without.close() }
        try await other.requireText("Ben · sit: " + #require(take.reach(of: unseen)))
        try await without.requireText("0:00.12")
        #expect(!without.containsText("pose guide sent"))
    }

    /// Ada sits in view. Ben sits at the same moment, far behind the camera.
    @Test(arguments: [BlockingGuide.pose, .layout])
    func aMarkSaysWhetherTheGuideSentDrewThatPerson(guide: BlockingGuide) async throws {
        let f = try Fixture()
        defer { f.remove() }
        var scene = f.scene
        var ben = scene.entities[0]
        ben.id = "ben"
        ben.name = "Ben"
        ben.placement.position = Vec3(0, 0, 60)
        scene.entities.append(ben)
        var track = scene.blocking[0].tracks[0]
        track.entityID = "ben"
        for index in track.marks.indices {
            track.marks[index].position = ben.placement.position
        }
        scene.blocking[0].tracks.append(track)
        scene.shots[0].guideFrames = [5]
        scene.shots[0].dialogue = [
            .init(id: "in", speakerID: "ada", startFrame: 8, text: "Is the kettle on already, or shall I do it?"),
            .init(id: "cut", speakerID: "ada", startFrame: 18, text: "Never mind."),
        ]
        let shot = scene.shots[0]
        let cues = try shot.cues(in: scene, sending: guide, drawnFrom: scene, catalog: .bundled())
        #expect(cues.filter { $0.source == .arrival }.map(\.drawn) == [true, false])

        let name = guide == .pose ? "pose.mp4" : "layout.mp4"
        let input = TakeInput(
            role: "controlVideo", slot: "controlVideo", sourceID: "x/control/\(name)", digest: "", retainedPath: name
        )
        var take = f.take(inputs: [input])
        take.request.beats = [.init(
            text: "Ada says: “Is the kettle on\n already, or shall I do it?” She sits.", frameCount: 22
        )]
        take.execution.submittedAt = .now
        func reach(_ label: String) throws -> String {
            let cue = try #require(cues.first { $0.label.hasPrefix(label) })
            return try #require(take.reach(of: cue))
        }
        #expect(take.sentGuide == guide)
        #expect(try reach("Ada · sit").hasPrefix("drawn in"))
        #expect(try reach("Ben · sit").hasPrefix("not drawn in"))
        #expect(try reach("Guide").contains("No picture was sent"))
        #expect(try reach("Ada · “Is the").contains("is in the prompt sent"))
        #expect(try reach("Ada · “Never").contains("is not in the prompt sent"))

        let clock = TakeReviewClock()
        let movie = try await reel(flash: 12, frames: 22, in: f.root, "take.mp4")
        clock.configure([movie], plannedFrames: 22)
        defer { clock.pause() }
        clock.check(cues.first { $0.label == "Ben · sit" })
        let controls = ShotControls(content: TakeReviewTransport(
            clock: clock, cues: cues, title: { _ in "Take 1" }, comparesRehearsal: false, sent: take
        ))
        defer { controls.close() }
        try await controls.requireText("Ben · sit: " + reach("Ben · sit"))

        // Without a guide the app claims nothing for the movement. An older take says nothing at all.
        take.inputs = []
        #expect(try reach("Ada · sit").contains("no moving guide was sent"))
        #expect(take.reach(of: .init(frame: 12, label: "Ada · sit")) == nil)
    }

    @MainActor
    private struct Fixture {
        let root = temporaryTestDirectory("take-rehearsal")
        let project: ProductionProject
        let scene: PrevisScene
        let shot: Shot
        var temporary: URL {
            root.appendingPathComponent("rebuilt")
        }

        init() throws {
            var project = try ProductionProject.create(at: root)
            var scene = try project.createScene(named: "Kitchen")
            let ada = PrevisEntity(
                id: "ada", assetID: "person.woman", name: "Ada",
                placement: .init(position: Vec3(0, 0, 0), heading: 0, scale: 1)
            )
            scene.entities = [ada]
            scene.shots[0].resize(frames: 22)
            func mark(_ id: String, _ time: Double, _ gait: Gait) -> ActorMark {
                ActorMark(
                    id: id, time: time, hold: 0, easeIn: 0, easeOut: 0, position: Vec3(0, 0, 0), gait: gait
                )
            }
            scene.blocking[0].tracks = [Track(entityID: "ada", marks: [mark("a", 0, .stand), mark("b", 0.5, .sit)])]
            self.project = project
            self.scene = scene
            shot = scene.shots[0]
        }

        func take(inputs: [TakeInput]) -> TakeRecord {
            TakeRecord(
                takeID: UUID(), shotID: shot.id, sceneRevision: scene.revision,
                request: TakeRequest(recipeID: .clip, seed: 1, expectedFrameCount: shot.frameCount, graph: [:]),
                inputs: inputs
            )
        }

        func remove() {
            try? FileManager.default.removeItem(at: root)
        }
    }
}
