import AVFoundation
@testable import ConceptStudio
import ImageIO
import PrevisCore
import Testing

@Suite("Production Take review")
@MainActor
struct TakeReviewTests {
    @Test func comparesDecodedFrameIdentitiesAcrossStartsCutsAndBackwardSteps() async throws {
        let root = temporaryTestDirectory()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let aURL = root.appendingPathComponent("A.mov"), bURL = root.appendingPathComponent("B.mov")
        try ProductionMovieFixture.copyNumbered(first: 0, frames: 9, to: aURL)
        try ProductionMovieFixture.copyNumbered(first: 8, frames: 4, to: bURL)
        let a = try #require(try await TakeReviewTiming(
            shotStart: .zero, timeline: MediaEditor.videoTimeline(url: aURL)
        ))
        let b = try #require(try await TakeReviewTiming(
            shotStart: TakeReviewTiming.shotTime(2), timeline: MediaEditor.videoTimeline(url: bURL)
        ))
        let reelA = TakeReviewClock.Reel(id: UUID(), url: aURL, timing: a)
        let reelB = TakeReviewClock.Reel(id: UUID(), url: bURL, timing: b)
        let clock = TakeReviewClock()
        clock.configure([reelA, reelB], plannedFrames: 9)
        defer { clock.pause() }
        #expect(b.presentationTime(at: 1) == nil)
        clock.scrub(to: 2)
        clock.markIn(at: clock.frame)
        clock.scrub(to: 5)
        clock.markOut(at: clock.frame)
        #expect(clock.marked == 2 ..< 6)
        #expect(try await Self.decodedNumber(at: clock.frame, in: reelA, url: aURL) == 5)
        #expect(try await Self.decodedNumber(at: clock.frame, in: reelB, url: bURL) == 11)
        clock.mode = .flip
        #expect(clock.displayedReels.map(\.id) == [reelA.id])
        clock.flip()
        #expect(clock.displayedReels.map(\.id) == [reelB.id])
        #expect(clock.frame == 5)
        clock.mode = .one
        #expect(clock.displayedReels.count == 1)
        clock.step(1)
        #expect(b.presentationTime(at: clock.frame) == nil)
        #expect(try await Self.decodedNumber(at: clock.frame, in: reelA, url: aURL) == 6)
        clock.toggle()
        clock.step(-1)
        #expect(!clock.playing)
        #expect(clock.frame == 5)
        #expect(try await Self.decodedNumber(at: clock.frame, in: reelB, url: bURL) == 11)
        clock.listen(to: .init(reel: reelB.id, index: 0))
        #expect(reelA.player.isMuted && reelB.player.isMuted, "The selected movie has no audio stream.")
        clock.listen(to: nil)
        #expect(reelA.player.isMuted && reelB.player.isMuted)
        clock.markOut(at: 0)
        #expect(clock.marked == 0 ..< 1)
        clock.markIn(at: 7)
        #expect(clock.marked == 7 ..< 8)
    }

    @Test func exactlyOneLocalAudioStreamIsEnabledDuringComparison() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("tone.wav")
        try Self.writeTone(to: url)
        let timing = try #require(TakeReviewTiming(
            shotStart: .zero, timeline: VideoTimeline(times: [.zero], end: CMTime(value: 1, timescale: 1))
        ))
        let a = TakeReviewClock.Reel(id: UUID(), url: url, timing: timing, audioTracks: 1)
        let b = TakeReviewClock.Reel(id: UUID(), url: url, timing: timing, audioTracks: 1)
        let clock = TakeReviewClock()
        clock.configure([a, b], plannedFrames: 24)
        defer { clock.pause() }
        for reel in [a, b] {
            #expect(await reel.player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero))
        }
        clock.listen(to: .init(reel: b.id, index: 0))
        #expect(a.player.isMuted && !b.player.isMuted)
        clock.listen(to: .init(reel: a.id, index: 0))
        #expect(!a.player.isMuted && b.player.isMuted)
        clock.listen(to: nil)
        #expect(a.player.isMuted && b.player.isMuted)
    }

    private static func writeTone(to url: URL) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 24000))
        buffer.frameLength = 24000
        let channel = try #require(buffer.floatChannelData?[0])
        for frame in 0 ..< 24000 {
            channel[frame] = Float(sin(Double(frame) * 0.1) * 0.25)
        }
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
    }

    @Test func mapsIrregularPresentationTimesAndNonzeroMovieOffset() throws {
        let timeline = VideoTimeline(
            times: [96, 98, 99, 102].map(TakeReviewTiming.shotTime), end: TakeReviewTiming.shotTime(104)
        )
        let timing = try #require(TakeReviewTiming(shotStart: TakeReviewTiming.shotTime(5), timeline: timeline))
        #expect(timing.presentationTime(at: 4) == nil)
        #expect(timing.presentationTime(at: 6) == timeline.times[0])
        #expect(timing.presentationTime(at: 7) == timeline.times[1])
        #expect(timing.presentationTime(at: 12) == timeline.times.last)
        #expect(timing.presentationTime(at: 13) == nil)
        #expect(timing.endFrameExclusive == 13)
    }

    private static func decodedNumber(at frame: Int, in reel: TakeReviewClock.Reel, url: URL) async throws -> Int {
        let time = try #require(reel.timing.presentationTime(at: frame))
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        // Decode the JPEG presentation sample with ImageIO, without allocating a VideoToolbox surface.
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        try #require(reader.startReading())
        defer { reader.cancelReading() }
        while let sample = output.copyNextSampleBuffer() {
            guard CMSampleBufferGetNumSamples(sample) > 0,
                  CMSampleBufferGetOutputPresentationTimeStamp(sample) == time,
                  let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            var data = Data(count: CMBlockBufferGetDataLength(block))
            let status = data.withUnsafeMutableBytes { target in
                CMBlockBufferCopyDataBytes(
                    block,
                    atOffset: 0,
                    dataLength: target.count,
                    destination: target.baseAddress!
                )
            }
            try #require(status == noErr)
            let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
            let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            let context = try #require(CGContext(
                data: nil,
                width: 64,
                height: 32,
                bitsPerComponent: 8,
                bytesPerRow: 64,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: 64, height: 32))
            let row = try #require(context.data?.assumingMemoryBound(to: UInt8.self)).advanced(by: 16 * 64)
            return (0 ..< 4).reduce(0) { n, bit in n + (row[bit * 16 + 8] > 128 ? 1 << bit : 0) }
        }
        throw StudioError.message("The numbered movie has no frame at the selected timestamp.")
    }
}
