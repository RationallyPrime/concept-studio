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
        try f.change { try $0.moveCut(between: first, and: cut.placements[1], to: 6) }
        let reopened = try ProductionProject.open(at: root)
        cut = try await reopened.resolveCut(scene: f.scene, edit: reopened.edit(for: f.scene.id))
        #expect(cut.placements.map(\.inFrame) == [0, 6] && cut.placements.map(\.outFrameExclusive) == [6, 9])
        #expect(cut.duration == whole.duration)
        let moved = try await export(cut, in: root)
        #expect(moved.frames == before.frames && moved.sound == before.sound)
        #expect(try f.project.take(sceneID: f.scene.id, shotID: f.take.shotID, id: f.take.id).completedMovie?.digest
            == f.take.completedMovie?.digest)
    }

    private func part(_ id: UUID, _ frames: Range<Int>) -> SceneCut.Placement {
        .init(
            id: id, name: "Shot", source: nil,
            range: .init(
                start: TakeReviewTiming.shotTime(frames.lowerBound), end: TakeReviewTiming.shotTime(frames.upperBound)
            ),
            frameCount: 209, inFrame: frames.lowerBound, outFrameExclusive: frames.upperBound
        )
    }

    @Test func aCutMovesWithinItsTwoPartsAndNoFurther() throws {
        let id = UUID()
        var edit = SceneEdit(placements: [.init(placementID: id, shotID: "shot", bypassSceneFinish: true)])
        let second = try edit.split(part(id, 0 ..< 209), at: 96)
        #expect(edit.placements.allSatisfy { $0.shotID == "shot" && $0.bypassSceneFinish == true })
        try edit.moveCut(between: part(id, 0 ..< 96), and: part(second, 96 ..< 209), to: 101)
        #expect(edit.placements[0].outFrameExclusive == 101 && edit.placements[1].inFrame == 101)
        #expect(edit.placements[0].inFrame == nil && edit.placements[1].outFrameExclusive == nil)

        let settled = edit
        for frame in [0, 209, -1] {
            #expect(throws: StudioError.self) {
                try edit.moveCut(between: part(id, 0 ..< 101), and: part(second, 101 ..< 209), to: frame)
            }
            #expect(throws: StudioError.self) { try edit.split(part(id, 0 ..< 209), at: frame) }
        }
        // Parts that no longer meet have no shared cut to move.
        #expect(throws: StudioError.self) {
            try edit.moveCut(between: part(id, 0 ..< 90), and: part(second, 101 ..< 209), to: 95)
        }
        #expect(edit == settled)
    }
}
