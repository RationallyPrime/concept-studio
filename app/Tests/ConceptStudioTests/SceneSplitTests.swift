import AVFoundation
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

@Suite("Split a shot in Edit") @MainActor
struct SceneSplitTests {
    private struct Fixture {
        let project: ProductionProject
        let scene: PrevisScene
        let take: TakeRecord

        func cut() async throws -> SceneCut {
            try await project.resolveCut(scene: scene, edit: project.edit(for: scene.id))
        }

        @MainActor func change(_ mutate: (inout SceneEdit) throws -> Void) throws {
            let before = try project.edit(for: scene.id)
            var after = before
            try mutate(&after)
            try project.saveEdit(after, replacing: before, for: scene.id)
        }
    }

    private func fixture(_ root: URL) async throws -> Fixture {
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "One take, two angles")
        let shot = try #require(scene.shots.first)
        let take = try await ProductionMovieFixture.deliver(
            in: project, sceneID: scene.id, shotID: shot.id, frames: 9, dialogue: true
        )
        try await project.commitChoice(project.prepareChoice(sceneID: scene.id, shotID: shot.id, takeID: take.id))
        let f = Fixture(project: project, scene: scene, take: take)
        try f.change { $0.placements = [.init(placementID: UUID(), shotID: shot.id)] }
        return f
    }

    /// Every exported frame's four numbered bands, and the exported sound.
    private func export(_ cut: SceneCut, in root: URL) async throws -> (frames: [[Bool]], sound: Data) {
        let folder = root.appendingPathComponent("export-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let movie = try await SceneExport.write(
            cut, mode: .movie, codec: .proRes, gainDB: 0, allowGaps: false, to: folder
        )
        let asset = AVURLAsset(url: movie)
        let reader = try AVAssetReader(asset: asset)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 32,
        ])
        reader.add(output)
        #expect(reader.startReading())
        var frames: [[Bool]] = []
        while let buffer = output.copyNextSampleBuffer()?.imageBuffer {
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            let row = CVPixelBufferGetBytesPerRow(buffer) * 16
            frames.append([8, 24, 40, 56].map { base[row + $0 * 4 + 1] > 127 })
        }
        let wav = folder.appendingPathComponent("sound.wav")
        let range = CMTimeRange(start: .zero, duration: cut.duration)
        try await TakeExcerptWriter.sound(movie, track: 0, range: range, to: wav)
        return try (frames, Data(contentsOf: wav))
    }

    @Test func splittingAndMovingTheCutChangesNoFrameAndNoSound() async throws {
        let root = temporaryTestDirectory("scene-split")
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root)
        let whole = try await f.cut()
        let before = try await export(whole, in: root)
        #expect(Set(before.frames).count > 4)

        // Any moment inside a frame names that frame. The first frame has nothing before it to split off.
        for frame in 0 ..< 9 {
            for part in [0.0, 0.5, 0.9] {
                let time = CMTime(seconds: (Double(frame) + part) / 24, preferredTimescale: 60000)
                #expect(whole.split(at: time)?.frame == (frame == 0 ? nil : frame))
            }
        }
        #expect(whole.split(at: whole.duration) == nil)

        let target = try #require(whole.split(at: TakeReviewTiming.shotTime(4)))
        try f.change { _ = try $0.split(target.item, at: target.frame) }
        var cut = try await f.cut()
        #expect(cut.placements.map(\.inFrame) == [0, 4] && cut.placements.map(\.outFrameExclusive) == [4, 9])
        #expect(cut.placements[0].id == whole.placements[0].id)
        let split = try await export(cut, in: root)
        #expect(split.frames == before.frames && split.sound == before.sound)

        let edit = try f.project.edit(for: f.scene.id)
        let first = try #require(cut.joined(before: cut.placements[1].id, in: edit))
        try f.change { try $0.moveCut(between: first, and: cut.placements[1], to: 6, in: cut) }
        let reopened = try ProductionProject.open(at: root)
        cut = try await reopened.resolveCut(scene: f.scene, edit: reopened.edit(for: f.scene.id))
        #expect(cut.placements.map(\.inFrame) == [0, 6] && cut.placements.map(\.outFrameExclusive) == [6, 9])
        #expect(cut.duration == whole.duration)
        let moved = try await export(cut, in: root)
        #expect(moved.frames == before.frames && moved.sound == before.sound)
        #expect(try f.project.take(sceneID: f.scene.id, shotID: f.take.shotID, id: f.take.id).completedMovie?.digest
            == f.take.completedMovie?.digest)
    }

    /// When each frame starts at an even rate, then when the last one ends.
    private func times(_ count: Int, rate: Double) -> [CMTime] {
        (0 ... count).map { CMTime(seconds: Double($0) / rate, preferredTimescale: 600_000) }
    }

    /// Parts of one take, as Edit resolves them, followed by another use of it.
    private func cut(_ parts: [(UUID, Range<Int>)], at times: [CMTime]) -> SceneCut {
        let count = times.count - 1
        let source = SceneCut.Source(
            url: URL(fileURLWithPath: "/take.mov"), span: .init(start: times[0], end: times[count]),
            size: CGSize(width: 64, height: 32), frameDuration: times[1] - times[0], hasAudio: false
        )
        return SceneCut(
            name: "Scene", size: source.size, frameDuration: TakeReviewTiming.shotTime(1),
            placements: (parts + [(UUID(), 0 ..< count)]).map { id, frames in
                var item = SceneCut.Placement(
                    id: id, name: "Shot", source: source,
                    range: .init(start: times[frames.lowerBound], end: times[frames.upperBound]), frameCount: count,
                    inFrame: frames.lowerBound, outFrameExclusive: frames.upperBound
                )
                item.frameTimes = times
                return item
            }
        )
    }

    /// Splits at every edit frame, tries every cut position, and returns the edit frames that can be split.
    private func everyCutKeepsTheNextShotInPlace(_ times: [CMTime]) throws -> [Int] {
        let id = UUID(), other = UUID(), count = times.count - 1
        let whole = cut([(id, 0 ..< count)], at: times)
        let length = Int((whole.placements[0].duration.seconds * 24).rounded())
        return try (0 ..< length).filter { tick in
            guard let target = whole.split(at: TakeReviewTiming.shotTime(tick)) else { return false }
            var edit = SceneEdit(placements: [.init(placementID: id, shotID: "shot")])
            _ = try edit.split(target.item, at: target.frame)
            let parts = cut([(id, 0 ..< target.frame), (other, target.frame ..< count)], at: times)
            #expect(parts.placements[1].offset == TakeReviewTiming.shotTime(tick))
            let positions = parts.positions(between: parts.placements[0], and: parts.placements[1])
            #expect(positions.contains(target.frame))
            for frame in 1 ..< count {
                let moved = cut([(id, 0 ..< frame), (other, frame ..< count)], at: times)
                #expect((moved.placements[2].offset == whole.placements[1].offset) == positions.contains(frame))
            }
            return true
        }
    }

    /// Edit rounds each part to 24 fps on its own, so a careless cut in a 30 or 48 fps take makes the scene longer.
    @Test(arguments: [12, 24, 25, 30000.0 / 1001, 30, 48, 60])
    func noCutEverMovesWhatFollows(rate: Double) throws {
        for count in 1 ... 30 {
            let ticks = try everyCutKeepsTheNextShotInPlace(times(count, rate: rate))
            if rate == 24 { #expect(ticks == Array(1 ..< count)) }
            if rate == 48, count.isMultiple(of: 2) { #expect(ticks == Array(1 ..< count / 2)) }
        }
    }

    @Test func unevenFramesAreDividedByTheirOwnTimes() throws {
        // Frames last 1.512, 0.888, 0.6 and 1 edit frames. An average would offer a first part of one.
        let short = [0, 0.063, 0.1, 0.125, 1.0 / 6].map { CMTime(seconds: $0, preferredTimescale: 600_000) }
        #expect(try everyCutKeepsTheNextShotInPlace(short) == [2, 3])
        for step in 1 ... 40 {
            var clock = 0.5
            let uneven = (0 ... 20).map { frame in
                defer { clock += 0.012 + Double((frame * step * 7) % 11) * 0.009 }
                return CMTime(seconds: clock, preferredTimescale: 600_000)
            }
            _ = try everyCutKeepsTheNextShotInPlace(uneven)
        }
    }

    /// Opening an existing edit must not change its length. 620 frames at 29.97 fps last 496.496 edit frames.
    @Test func existingEditsKeepTheirRounding() {
        #expect(cut([], at: times(620, rate: 30000.0 / 1001)).duration == TakeReviewTiming.shotTime(496))
    }

    @Test func aCutMovesWithinItsTwoPartsAndNoFurther() throws {
        let id = UUID()
        var edit = SceneEdit(placements: [.init(placementID: id, shotID: "shot", bypassSceneFinish: true)])
        let frames = times(209, rate: 24)
        let whole = cut([(id, 0 ..< 209)], at: frames)
        let second = try edit.split(whole.placements[0], at: 96)
        #expect(edit.placements.allSatisfy { $0.shotID == "shot" && $0.bypassSceneFinish == true })
        func move(_ parts: SceneCut, to frame: Int) throws {
            try edit.moveCut(between: parts.placements[0], and: parts.placements[1], to: frame, in: parts)
        }
        try move(cut([(id, 0 ..< 96), (second, 96 ..< 209)], at: frames), to: 101)
        #expect(edit.placements[0].outFrameExclusive == 101 && edit.placements[1].inFrame == 101)
        #expect(edit.placements[0].inFrame == nil && edit.placements[1].outFrameExclusive == nil)

        let settled = edit
        for frame in [0, 209, -1] {
            #expect(throws: StudioError.self) {
                try move(cut([(id, 0 ..< 101), (second, 101 ..< 209)], at: frames), to: frame)
            }
            #expect(throws: StudioError.self) { try edit.split(whole.placements[0], at: frame) }
        }
        // Parts that no longer meet have no shared cut to move.
        #expect(throws: StudioError.self) {
            try move(cut([(id, 0 ..< 90), (second, 101 ..< 209)], at: frames), to: 95)
        }
        #expect(edit == settled)
    }

    /// Eight frames at 48 fps fill four edit frames. The shot is used twice, so a longer first use would move the
    /// second.
    @Test func a48fpsTakeKeepsTheSceneLengthThroughReopeningAndUndo() async throws {
        let root = temporaryTestDirectory("scene-split-48")
        let preferences = IsolatedDefaults()
        defer { preferences.remove(); try? FileManager.default.removeItem(at: root) }
        var f = try await fixture(root)
        let take = try await deliver(in: f) {
            try ProductionMovieFixture.copy("finished-1-5-48fps", ext: "mov", to: $0)
        }
        f = Fixture(project: f.project, scene: f.scene, take: take)
        try await f.project.commitChoice(
            f.project.prepareChoice(sceneID: f.scene.id, shotID: take.shotID, takeID: take.id)
        )
        try f.change { $0.placements = (0 ..< 2).map { _ in .init(placementID: UUID(), shotID: take.shotID) } }
        let session = makeTestSession(preferences: preferences.defaults)
        session.production = f.project
        session.openScene(f.scene.id, edit: true)
        let history = session.editHistory(for: f.scene.id)
        func step(_ name: String, _ mutate: (inout SceneEdit) throws -> Void) async throws -> SceneCut {
            let before = try f.project.edit(for: f.scene.id)
            try f.change(mutate)
            try history.record(name, from: before, to: f.project.edit(for: f.scene.id))
            let reopened = try ProductionProject.open(at: root)
            return try await reopened.resolveCut(scene: f.scene, edit: reopened.edit(for: f.scene.id))
        }
        let start = try f.project.edit(for: f.scene.id), whole = try await f.cut()
        #expect(whole.placements.map(\.frameCount) == [8, 8] && whole.duration == TakeReviewTiming.shotTime(8))

        let target = try #require(whole.split(at: TakeReviewTiming.shotTime(1)))
        #expect(target.frame == 2)
        var cut = try await step("split") { _ = try $0.split(target.item, at: target.frame) }
        let split = try f.project.edit(for: f.scene.id)
        #expect(cut.duration == whole.duration && cut.placements[2].offset == whole.placements[1].offset)
        #expect(cut.positions(between: cut.placements[0], and: cut.placements[1]) == [2, 4, 6])
        #expect(throws: StudioError.self) {
            try f.change { try $0.moveCut(between: cut.placements[0], and: cut.placements[1], to: 3, in: cut) }
        }
        cut = try await step("cut") { [cut] in
            try $0.moveCut(between: cut.placements[0], and: cut.placements[1], to: 4, in: cut)
        }
        #expect(cut.duration == whole.duration && cut.placements[2].offset == whole.placements[1].offset)
        history.undo()
        #expect(try f.project.edit(for: f.scene.id) == split)
        history.undo()
        #expect(try f.project.edit(for: f.scene.id) == start)
    }

    @Test func aMovieWithUnevenFramesResolvesToTheLengthsSplitPromised() async throws {
        let root = temporaryTestDirectory("scene-split-uneven")
        defer { try? FileManager.default.removeItem(at: root) }
        var f = try await fixture(root)
        let take = try await deliver(in: f) { try await uneven([0, 0.063, 0.1, 0.125], end: 1.0 / 6, to: $0) }
        f = Fixture(project: f.project, scene: f.scene, take: take)
        try await f.project.commitChoice(
            f.project.prepareChoice(sceneID: f.scene.id, shotID: take.shotID, takeID: take.id)
        )
        try f.change { $0.placements = (0 ..< 2).map { _ in .init(placementID: UUID(), shotID: take.shotID) } }
        let whole = try await f.cut()
        #expect(whole.placements[0].frameCount == 4 && whole.duration == TakeReviewTiming.shotTime(8))
        #expect(whole.split(at: TakeReviewTiming.shotTime(1)) == nil)
        let target = try #require(whole.split(at: TakeReviewTiming.shotTime(2)))
        #expect(target.frame == 2)
        try f.change { _ = try $0.split(target.item, at: target.frame) }
        var cut = try await f.cut()
        #expect(cut.placements[1].offset == TakeReviewTiming.shotTime(2) && cut.duration == whole.duration)
        for frame in cut.positions(between: cut.placements[0], and: cut.placements[1]) {
            try f.change { [cut] in
                try $0.moveCut(between: cut.placements[0], and: cut.placements[1], to: frame, in: cut)
            }
            cut = try await f.cut()
            #expect(cut.placements[1].inFrame == frame && cut.duration == whole.duration)
        }
    }

    private func uneven(_ times: [Double], end: Double, to url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        writer.movieTimeScale = 6000
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.proRes422, AVVideoWidthKey: 64, AVVideoHeightKey: 32,
        ])
        input.mediaTimeScale = 6000
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for time in times {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(1))
            }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 64, 32, kCVPixelFormatType_32BGRA, nil, &buffer)
            let frame = try #require(buffer)
            #expect(adaptor.append(frame, withPresentationTime: CMTime(seconds: time, preferredTimescale: 6000)))
        }
        writer.endSession(atSourceTime: CMTime(seconds: end, preferredTimescale: 6000))
        input.markAsFinished()
        await writer.finishWriting()
        #expect(writer.status == .completed)
    }

    private func deliver(in f: Fixture, write: (URL) async throws -> Void) async throws -> TakeRecord {
        let shot = f.take.shotID, id = UUID()
        let folder = try f.project.takeFolder(sceneID: f.scene.id, shotID: shot, id: id)
            .appendingPathComponent("outputs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let movie = folder.appendingPathComponent("movie.mov")
        try await write(movie)
        var take = TakeRecord(takeID: id, shotID: shot, sceneRevision: 1, request: f.take.request, inputs: [])
        take.outputs = try await [TakeOutput(
            server: .init(filename: "movie.mov", subfolder: "", type: "output"), role: .playable,
            relativePath: ComputeJobRequest.relative(movie, within: f.project.directory), format: "mov",
            byteCount: Data(contentsOf: movie).count, digest: RunArtifacts.sha256(of: movie), downloadedAt: Date(),
            media: TakeMedia.measure(movie)
        )]
        take.execution.state = .done
        try f.project.saveTake(take, sceneID: f.scene.id)
        return take
    }
}
