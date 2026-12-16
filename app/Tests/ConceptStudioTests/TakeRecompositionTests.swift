import AppKit
import AVFoundation
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

@Suite("New set for a take") @MainActor
struct TakeRecompositionTests {
    private struct Fixture {
        let project: ProductionProject
        let sceneID: String
        let take: TakeRecord
        let movie: URL
        let root: URL
    }

    /// A 64 × 32 take whose mask is full over the left quarter, half over the next, and clear over the rest.
    private func fixture(_ root: URL, sound: Bool, masked: Int? = nil) async throws -> Fixture {
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "New set")
        let shot = try #require(scene.shots.first?.id)
        let count = sound ? 9 : 4
        let take = try await ProductionMovieFixture.deliver(
            in: project, sceneID: scene.id, shotID: shot, frames: count, dialogue: sound
        )
        let output = try #require(take.completedMovie)
        let frames = 0 ..< (masked ?? count)
        var mask = RepairMask(sourceDigest: output.digest, width: 64, height: 32, frames: frames)
        let folder = root.appendingPathComponent("mattes")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let pictures = try frames.map { frame in
            let url = folder.appendingPathComponent("\(frame).png")
            try picture(64, 32) { x in x < 16 ? 255 : x < 32 ? 128 : 0 }.write(to: url)
            return url
        }
        mask = try project.importRepairMask(pictures, whiteKeeps: false, into: mask, for: take, sceneID: scene.id)
        try await mask.approve(project.approval(of: mask, frames: frames, for: take, sceneID: scene.id))
        try project.saveRepairMask(mask, for: take, sceneID: scene.id)
        return try Fixture(
            project: project, sceneID: scene.id, take: take,
            movie: project.reviewMovieURL(output, sceneID: scene.id, shotID: shot, takeID: take.id), root: root
        )
    }

    private func picture(_ width: Int, _ height: Int, _ value: (Int) -> UInt8) throws -> Data {
        let pixels = Data((0 ..< width * height).map { value($0 % width) })
        let provider = try #require(CGDataProvider(data: pixels as CFData))
        let image = try #require(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [], provider: provider, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent
        ))
        return try MediaEditor.png(image)
    }

    private func white(_ root: URL) throws -> URL {
        let url = root.appendingPathComponent("White stage.png")
        try picture(64, 32) { _ in 255 }.write(to: url)
        return url
    }

    /// The green value of one pixel in each 16-pixel column, for every frame.
    private func bands(_ movie: URL, scale: Int = 1) async throws -> [[Int]] {
        let asset = AVURLAsset(url: movie)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(
            track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        reader.add(output)
        #expect(reader.startReading())
        var frames: [[Int]] = []
        while let buffer = output.copyNextSampleBuffer()?.imageBuffer {
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            let row = CVPixelBufferGetBytesPerRow(buffer) * 16 * scale
            frames.append([8, 24, 40, 56].map { Int(base[row + $0 * scale * 4 + 1]) })
        }
        return frames
    }

    private func near(_ value: Int, _ wanted: Int) -> Bool {
        abs(value - wanted) <= 4
    }

    /// Half of white light over black is 180 in BT.709. Averaging the stored numbers would give 128.
    @Test func halfCoverageMixesLightAndTheKeptPixelsAreCopied() throws {
        let kept = Data([0, 0, 0, 255, 0, 0, 0, 255, 13, 77, 201, 255])
        let set = Data([255, 255, 255, 255, 255, 255, 255, 255, 90, 91, 92, 255])
        let mixed = try PerformanceComposite.blend(kept, over: set, coverage: Data([0, 127, 255]), curve: .itu709)
        #expect(Array(mixed) == [255, 255, 255, 255, 180, 180, 180, 255, 13, 77, 201, 255])
        #expect(throws: (any Error).self) {
            try PerformanceComposite.blend(kept, over: set, coverage: Data([0, 127]), curve: .itu709)
        }
    }

    @Test func theNewTakeKeepsThePerformanceSoundAndSourcesAfterReopening() async throws {
        let root = temporaryTestDirectory("new-set")
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root, sound: true)
        let set = try white(root)
        let before = try await bands(f.movie)
        let edit = try f.project.edit(for: f.sceneID)
        let made = try await f.project.recompose(
            takeID: f.take.id, sceneID: f.sceneID, shotID: f.take.shotID, over: set,
            digest: RunArtifacts.sha256(of: set), kept: .rest
        )

        let reopened = try ProductionProject.open(at: root)
        let child = try reopened.take(sceneID: f.sceneID, shotID: f.take.shotID, id: made.id)
        let output = try #require(child.completedMovie)
        let movie = try reopened.reviewMovieURL(
            output, sceneID: f.sceneID, shotID: child.shotID, takeID: child.id
        )
        #expect(try RunArtifacts.sha256(of: movie) == output.digest)
        #expect(child.parentTakeID == f.take.id && child.origin == "recompose" && !child.canReuseSettings)
        let saved = try #require(child.recomposition)
        let mask = try #require(try reopened.repairMask(for: f.take, sceneID: f.sceneID))
        #expect(saved.sourceDigest == f.take.completedMovie?.digest && saved.maskDigest == mask.approval?.digest)
        #expect(try saved.setDigest == RunArtifacts.sha256(of: set))
        for input in child.inputs {
            #expect(try RunArtifacts.sha256(of: root.appendingPathComponent(input.retainedPath)) == input.digest)
        }

        let after = try await bands(movie)
        #expect(before.count == 9 && after.count == 9)
        for (old, new) in zip(before, after) {
            #expect(near(new[0], 255))
            #expect(near(new[1], old[1] > 127 ? 255 : 180))
            #expect(near(new[2], old[2]) && near(new[3], old[3]))
        }
        func sound(_ movie: URL) async throws -> Data {
            let file = root.appendingPathComponent(UUID().uuidString + ".wav")
            try await TakeExcerptWriter.sound(
                movie, track: 0, range: .init(start: .zero, duration: CMTime(value: 9, timescale: 24)), to: file
            )
            return try Data(contentsOf: file)
        }
        #expect(try await sound(movie) == sound(f.movie))
        #expect(try RunArtifacts.sha256(of: f.movie) == f.take.completedMovie?.digest)
        #expect(try reopened.edit(for: f.sceneID) == edit)
    }

    @Test func aMovingSetKeepsPaceAndTheOtherSideOfTheMaskCanBeKept() async throws {
        let root = temporaryTestDirectory("new-set-moving")
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root, sound: false)
        // The same shape at twice the size, so each frame is also scaled.
        let set = root.appendingPathComponent("set.mov")
        try ProductionMovieFixture.copy("take-2x", ext: "mov", to: set)
        #expect(try await TakeMedia.measure(set).width == 128)
        let made = try await f.project.recompose(
            takeID: f.take.id, sceneID: f.sceneID, shotID: f.take.shotID, over: set,
            digest: RunArtifacts.sha256(of: set), kept: .marked
        )
        let output = try #require(made.completedMovie)
        let result = try await bands(f.project.reviewMovieURL(
            output, sceneID: f.sceneID, shotID: made.shotID, takeID: made.id
        ))
        let mask = try #require(try f.project.repairMask(for: f.take, sceneID: f.sceneID))
        let backdrop = try await f.project.backdrop(set, for: #require(output.media))
        for frame in result.indices {
            let shown = try #require(try await f.project.recomposedFrame(
                frame, of: f.take, sceneID: f.sceneID, mask: mask, kept: .marked, over: backdrop
            ))
            let pixels = try PerformanceComposite.pixels(ofFrame: shown, width: 64, height: 32)
            #expect([8, 24, 40, 56].enumerated().allSatisfy { index, x in
                near(Int(pixels[(16 * 64 + x) * 4 + 1]), result[frame][index])
            })
        }
        let performance = try await bands(f.movie), stage = try await bands(set, scale: 2)
        #expect(result.count == 4)
        for frame in result.indices {
            #expect(near(result[frame][0], performance[frame][0]))
            #expect(near(result[frame][2], stage[frame][2]) && near(result[frame][3], stage[frame][3]))
        }
    }

    /// No model made the composite. The take under it did, so its model and terms still have to be listed.
    @Test func aDeliveredCutNamesTheMacAndTheModelBehindThePerformance() async throws {
        let root = temporaryTestDirectory("new-set-delivered")
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root, sound: true)
        let made = try await f.project.recompose(
            takeID: f.take.id, sceneID: f.sceneID, shotID: f.take.shotID, over: white(root),
            digest: RunArtifacts.sha256(of: white(root)), kept: .rest
        )
        try await f.project.commitChoice(
            f.project.prepareChoice(sceneID: f.sceneID, shotID: f.take.shotID, takeID: made.id)
        )
        let scene = try #require(f.project.scenes.first { $0.id == f.sceneID })
        try f.project.updatePlacements(for: f.sceneID, edit: f.project.edit(for: f.sceneID), placements: [
            .init(placementID: UUID(), shotID: f.take.shotID, inFrame: 0, outFrameExclusive: 9),
        ])
        let edit = try f.project.edit(for: f.sceneID)
        let report = try await f.project.deliveryProvenance(
            scene: scene, edit: edit, cut: f.project.resolveCut(scene: scene, edit: edit), exportMode: .movie,
            exportCodec: .proRes
        )
        let placement = try #require(report.placements.first)
        #expect(placement.outputDigest == made.completedMovie?.digest)
        #expect(placement.engineID == nil && placement.engineName == "Made on this Mac")
        #expect(placement.ancestors.map(\.id) == [f.take.id])
        #expect(report.enginesUsed.map(\.id) == [ShotRenderModel.h3.rawValue])
        #expect(placement.references.first { $0.role == "mask" }?.provenanceNote == "Approved performance mask")
        // The app cannot know where an imported picture came from, and the report says so.
        #expect(placement.references.first { $0.role == "set" }?.verified == false)
    }

    /// The file behind a chosen set can change on disk while the sheet is open.
    @Test func onlyThePreviewedSetIsUsedAndTheSameFileCanBeChosenAgain() async throws {
        let root = temporaryTestDirectory("new-set-replaced")
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root, sound: true)
        let set = try white(root)
        let mask = try f.project.wholeMask(for: f.take, sceneID: f.sceneID)
        var made: TakeRecord?
        let controls = ShotControls(content: NewSetSheet(
            project: f.project, sceneID: f.sceneID, take: f.take, takeName: "Take 1", mask: mask, frame: 0,
            pick: { set }, made: { made = $0 }
        ))
        defer { controls.close() }
        func makeTake() async throws {
            try #require(await eventually(within: 10) { controls.isEnabled("Make take") })
            try await controls.press("Make take")
        }
        #expect(!controls.isEnabled("Make take"))
        try await controls.press("Choose a set…")
        try #require(await eventually(within: 10) { controls.isEnabled("Make take") })
        try picture(64, 32) { _ in 90 }.write(to: set)
        try await makeTake()
        try await controls.requireText(TakeRecomposition.changedSet)
        #expect(made == nil)
        #expect(try f.project.takeIDs(sceneID: f.sceneID, shotID: f.take.shotID) == [f.take.id])

        try await controls.press("Choose another…")
        try await makeTake()
        try #require(await eventually(within: 10) { made != nil })
        #expect(try made?.recomposition?.setDigest == RunArtifacts.sha256(of: set))
    }

    /// Delivered H3 takes are tagged sRGB. Their own values have to survive, and a BT.709 set has to show the same
    /// light beside them. Grey 180 in BT.709 is 188 in sRGB, and half of it over grey 100 is 152.
    @Test func anSRGBTakeKeepsItsOwnValuesAndTagOverARec709Set() async throws {
        let root = temporaryTestDirectory("new-set-srgb")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let take = root.appendingPathComponent("take.mov"), set = root.appendingPathComponent("set.mov")
        let output = root.appendingPathComponent("out.mov")
        let standard = [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
        ]
        try await tagged(
            take, standard.merging([AVVideoTransferFunctionKey: AVVideoTransferFunction_IEC_sRGB]) { $1 }, grey: 100
        )
        try await tagged(set, standard, grey: 180)
        #expect(try await PerformanceComposite.curve(of: take) == .sRGB)
        try await PerformanceComposite.write(
            take, over: .movie(set), width: 64, height: 32, frameCount: 4, to: output,
            coverage: { _ in Data((0 ..< 64 * 32).map { [255, 127, 0, 0][$0 % 64 / 16] }) }
        )
        #expect(try await PerformanceComposite.curve(of: output) == .sRGB)
        for frame in try await bands(output) {
            #expect(near(frame[0], 100) && near(frame[1], 152) && near(frame[2], 188))
        }
        // The preview reads the same stored values, whichever tag the movie has.
        for (url, grey) in [(take, 100), (set, 180)] {
            let frame = try await MediaEditor.frame(url: url, at: .zero, pixels: 0).image
            let pixels = try PerformanceComposite.pixels(ofFrame: frame, width: 64, height: 32)
            #expect(near(Int(pixels[16 * 64 * 4 + 33]), grey))
        }
        // A still of grey 188 is the same light as 180 in BT.709.
        let still = try #require(PhotoThumbnails.decode(grey(188, in: root), maxPixels: 64))
        for (curve, wanted) in [(PerformanceComposite.Curve.sRGB, 188), (.itu709, 180)] {
            let pixels = try PerformanceComposite.pixels(of: still, width: 64, height: 32, curve: curve)
            #expect(near(Int(pixels[16 * 64 * 4 + 33]), wanted))
        }
    }

    private func grey(_ value: UInt8, in root: URL) throws -> URL {
        let url = root.appendingPathComponent("grey.png")
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: nil, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 256, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        try memset(#require(context.data), Int32(value), 256 * 32)
        let image = try #require(context.makeImage())
        try MediaEditor.png(image).write(to: url)
        return url
    }

    @Test func hdrAndWideColourMoviesAreRefused() async throws {
        let root = temporaryTestDirectory("new-set-colour")
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root, sound: false)
        let media = try #require(f.take.completedMovie?.media)
        let wide = [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020,
        ]
        let standard = [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
        ]
        let movies = [
            "hlg": wide.merging([AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG]) { $1 },
            "pq": wide.merging([AVVideoTransferFunctionKey: AVVideoTransferFunction_SMPTE_ST_2084_PQ]) { $1 },
            "p3": standard.merging([AVVideoColorPrimariesKey: AVVideoColorPrimaries_P3_D65]) { $1 },
            "standard": standard,
        ]
        for (name, colour) in movies {
            let set = root.appendingPathComponent(name + ".mov")
            try await tagged(set, colour)
            if name == "standard" {
                _ = try await f.project.backdrop(set, for: media)
            } else {
                await #expect(throws: ShotsMediaError.self) { try await f.project.backdrop(set, for: media) }
                // The take itself goes through the same check.
                await #expect(throws: ShotsMediaError.self) {
                    try await PerformanceComposite.write(
                        set, over: .movie(f.movie), width: 64, height: 32, frameCount: 4,
                        to: root.appendingPathComponent("out.mov"), coverage: { _ in Data(count: 64 * 32) }
                    )
                }
            }
        }
    }

    /// Four grey frames with the given colour tags.
    private func tagged(_ url: URL, _ colour: [String: String], grey: UInt8 = 0) async throws {
        let writer = try AVAssetWriter(url: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.proRes422HQ, AVVideoWidthKey: 64, AVVideoHeightKey: 32,
            AVVideoColorPropertiesKey: colour,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        try #require(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0 ..< 4 {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 64, 32, kCVPixelFormatType_32BGRA, nil, &buffer)
            let made = try #require(buffer)
            CVPixelBufferLockBaseAddress(made, [])
            memset(CVPixelBufferGetBaseAddress(made), Int32(grey), CVPixelBufferGetDataSize(made))
            CVPixelBufferUnlockBaseAddress(made, [])
            try #require(await eventually(within: 10) { input.isReadyForMoreMediaData })
            try #require(try adaptor.append(made, withPresentationTime: TakeReviewTiming.shotTime(frame)))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: TakeReviewTiming.shotTime(4))
        await writer.finishWriting()
        try #require(writer.status == .completed)
    }

    @Test func stoppingPartwayLeavesNoTake() async throws {
        let root = temporaryTestDirectory("new-set-stopped")
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root, sound: true)
        let set = try white(root)
        var work: Task<TakeRecord, any Error>?
        var reached = 0
        work = Task {
            try await f.project.recompose(
                takeID: f.take.id, sceneID: f.sceneID, shotID: f.take.shotID, over: set,
                digest: RunArtifacts.sha256(of: set), kept: .rest,
                progress: { reached = $0; if $0 == 3 { work?.cancel() } }
            )
        }
        await #expect(throws: CancellationError.self) { try await work?.value }
        #expect(reached == 3)
        #expect(try f.project.takeIDs(sceneID: f.sceneID, shotID: f.take.shotID) == [f.take.id])
    }

    @Test func aBadSetMaskOrMovieMakesNothing() async throws {
        let root = temporaryTestDirectory("new-set-refused")
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root, sound: true)
        func refused(_ set: URL) async throws {
            await #expect(throws: (any Error).self) {
                try await f.project.recompose(
                    takeID: f.take.id, sceneID: f.sceneID, shotID: f.take.shotID, over: set,
                    digest: RunArtifacts.sha256(of: set), kept: .rest
                )
            }
            #expect(try f.project.takeIDs(sceneID: f.sceneID, shotID: f.take.shotID) == [f.take.id])
        }
        try await refused(root.appendingPathComponent("missing.png"))
        let short = root.appendingPathComponent("short.mov")
        try ProductionMovieFixture.copyNumbered(first: 8, frames: 4, to: short)
        try await refused(short)
        let square = root.appendingPathComponent("square.mp4")
        try ProductionMovieFixture.copy(frames: 124, to: square)
        try await refused(square)

        let set = try white(root)
        var mask = try #require(try f.project.repairMask(for: f.take, sceneID: f.sceneID))
        let whole = mask
        try await mask.approve(f.project.approval(of: mask, frames: 0 ..< 5, for: f.take, sceneID: f.sceneID))
        try f.project.saveRepairMask(mask, for: f.take, sceneID: f.sceneID)
        try await refused(set)
        try f.project.saveRepairMask(whole, for: f.take, sceneID: f.sceneID)
        try (Data(contentsOf: f.movie) + Data([0, 0, 0, 8]) + Data("free".utf8)).write(to: f.movie)
        try await refused(set)
    }
}

extension ShotControls {
    func isEnabled(_ label: String) -> Bool {
        let enabled: Bool? = find(label, control: true)?.isAccessibilityEnabled?()
        return enabled == true
    }
}
