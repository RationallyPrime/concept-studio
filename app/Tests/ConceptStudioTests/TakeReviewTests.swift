import AVFoundation
@testable import ConceptStudio
import Observation
import PrevisCore
import Testing

/// Hold a local movie until the test releases it, independent of disk speed and cache state.
@MainActor private final class HeldMovie: NSObject, @preconcurrency AVAssetResourceLoaderDelegate {
    private var pending: [AVAssetResourceLoadingRequest] = []
    private var bytes: Data?
    private var asked = false
    private var waiter: CheckedContinuation<Void, Never>?

    /// Resumes on the main actor's next turn after AVFoundation first asks for the movie.
    func firstRequest() async {
        if asked { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func resourceLoader(
        _: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest
    ) -> Bool {
        pending.append(request)
        if let bytes {
            release(bytes)
        } else {
            asked = true
            waiter?.resume()
            waiter = nil
        }
        return true
    }

    func release(_ movie: Data) {
        bytes = movie
        let requests = pending
        pending.removeAll()
        for request in requests where !request.isCancelled {
            let info = request.contentInformationRequest
            info?.contentType = AVFileType.mov.rawValue
            info?.contentLength = Int64(movie.count)
            info?.isByteRangeAccessSupported = true
            if let data = request.dataRequest {
                let start = Int(data.currentOffset)
                let end = data.requestsAllDataToEndOfResource ? movie.count
                    : min(movie.count, Int(data.requestedOffset) + data.requestedLength)
                if start < end { data.respond(with: movie[start ..< end]) }
            }
            request.finishLoading()
        }
    }
}

@Suite("Production Take review")
@MainActor
struct TakeReviewTests {
    @Test(arguments: [false, true])
    func earlyPlayWaitsForBothReelsUnlessScrubbed(scrub: Bool) async throws {
        let root = temporaryTestDirectory()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let movie = root.appendingPathComponent("Numbered.mov")
        try ProductionMovieFixture.copyNumbered(first: 0, frames: 9, to: movie)
        let timing = try #require(try await TakeReviewTiming(
            shotStart: .zero, timeline: MediaEditor.videoTimeline(url: movie)
        ))
        let bytes = try Data(contentsOf: movie)
        let loaded = TakeReviewClock.Reel(id: UUID(), url: movie, timing: timing)
        try #require(await loaded.waitUntilReady())
        let held = HeldMovie()
        let asset = try AVURLAsset(url: #require(URL(string: "fixture://review/\(UUID())/Numbered.mov")))
        asset.resourceLoader.setDelegate(held, queue: .main)
        let loading = TakeReviewClock.Reel(id: UUID(), item: AVPlayerItem(asset: asset), timing: timing, audioTracks: 0)
        let clock = TakeReviewClock()
        clock.configure([loading, loaded], plannedFrames: 9)
        // The resource loader delegate is weak and AVFoundation can ask for more ranges after release.
        defer {
            clock.pause()
            withExtendedLifetime(held) {}
        }
        clock.toggle()
        // AVFoundation fails an item whose request goes unanswered for a minute or two (measured: failures from
        // 75 s), and on a loaded runner each suspension here can wait a long time for the main actor. So the movie
        // is held across this one suspension only. toggle() queued the clock's task before it, so when this resumes
        // the clock is already waiting on the reel that has not loaded.
        await held.firstRequest()
        try #require(clock.playing && !loading.ready)
        #expect(clock.frame == 0 && loaded.player.rate == 0 && loading.player.rate == 0)
        let stopped = AsyncGate()
        _ = withObservationTracking { clock.playing } onChange: { Task { await stopped.open() } }
        if scrub { clock.scrub(to: 2) }
        held.release(bytes)
        let ready = await loading.waitUntilReady()
        try #require(ready, "\(String(describing: loading.player.currentItem?.error))")
        await stopped.wait()
        #expect(loading.ready && !clock.playing)
        #expect(clock.frame == (scrub ? 2 : 8))
    }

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

    @Test func cutComparisonPlaysEveryStreamOnOnlyTheSelectedReel() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("tone.wav")
        try Self.writeTone(to: url)
        let asset = AVURLAsset(url: url)
        let source = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        let range = try await source.load(.timeRange)
        let timing = try #require(TakeReviewTiming(
            shotStart: .zero, timeline: VideoTimeline(times: [.zero], end: range.duration)
        ))
        let composition = AVMutableComposition()
        for _ in 0 ..< 2 {
            let track = try #require(composition.addMutableTrack(
                withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid
            ))
            try track.insertTimeRange(range, of: source, at: .zero)
        }
        let reels = (0 ..< 2).map { _ in
            TakeReviewClock.Reel(id: UUID(), item: AVPlayerItem(asset: composition), timing: timing, audioTracks: 2)
        }
        let clock = TakeReviewClock()
        clock.configure(reels, plannedFrames: 24)
        defer { clock.pause() }
        for reel in reels {
            #expect(await reel.player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero))
            let streams = try #require(reel.player.currentItem?.tracks)
            clock.listen(to: .init(reel: reel.id, index: 0))
            #expect(streams.map(\.isEnabled) == [true, false])
            clock.listen(to: .init(reel: reel.id, index: nil))
            #expect(streams.map(\.isEnabled) == [true, true])
            #expect(reels.filter { !$0.player.isMuted }.map(\.id) == [reel.id])
        }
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

    @Test func roundedTrackEndDoesNotRepeatTheLastFrameOrExtendRepairMarks() throws {
        let media = TakeMedia(
            startSeconds: 0, frameCount: 175, frameRateNumerator: 175_000, frameRateDenominator: 7292,
            durationSeconds: 7.292, presentationTimes: (0 ..< 175).map { Double($0) / 24 },
            width: 672, height: 384, audioTracks: 1
        )
        let timing = try #require(TakeReviewTiming(media: media))
        #expect(timing.timeline.end == CMTime(value: 7292, timescale: 1000))
        #expect(timing.presentationTime(at: 174) == timing.timeline.times.last)
        #expect(timing.sourceTime(at: 175) == nil)
        let reel = TakeReviewClock.Reel(
            id: UUID(), item: AVPlayerItem(asset: AVMutableComposition()), timing: timing, audioTracks: 0
        )
        let clock = TakeReviewClock()
        clock.configure([reel], plannedFrames: media.frameCount)
        clock.scrub(to: 175)
        clock.markOut(at: clock.frame)
        #expect(clock.frameCount == 175 && clock.frame == 174)
        #expect(clock.marked == 0 ..< 175)
    }

    @Test func roundedSampleTimesReachEveryFrameIncludingTheLast() throws {
        var media = TakeMedia(
            startSeconds: 0, frameCount: 158, frameRateNumerator: 158_000, frameRateDenominator: 6584,
            durationSeconds: 6.584, presentationTimes: (0 ..< 158).map { (Double($0) * 1000 / 24).rounded() / 1000 },
            width: 672, height: 384, audioTracks: 0
        )
        let timing = try #require(TakeReviewTiming(media: media))
        #expect(timing.endFrameExclusive == 158)
        #expect(timing.sourceTime(at: 157) == CMTime(value: 6542, timescale: 1000))
        #expect(timing.sourceTime(at: 158) == nil)
        #expect((0 ..< 158).compactMap(timing.presentationTime(at:)) == timing.timeline.times)
        media.startSeconds = 1.0 / 48
        let shifted = try #require(TakeReviewTiming(media: media))
        #expect(shifted.sourceTime(at: 1) == CMTime(value: 1, timescale: 48))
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
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        reader.add(output)
        try #require(reader.startReading())
        defer { reader.cancelReading() }
        while let sample = output.copyNextSampleBuffer() {
            guard CMSampleBufferGetOutputPresentationTimeStamp(sample) == time,
                  let pixels = sample.imageBuffer else { continue }
            CVPixelBufferLockBaseAddress(pixels, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
            let base = try #require(CVPixelBufferGetBaseAddress(pixels)?.assumingMemoryBound(to: UInt8.self))
            let row = base.advanced(by: 16 * CVPixelBufferGetBytesPerRow(pixels))
            // BGRA: the green byte of each 16-pixel label block's centre column.
            return (0 ..< 4).reduce(0) { n, bit in n + (row[(bit * 16 + 8) * 4 + 1] > 128 ? 1 << bit : 0) }
        }
        throw StudioError.message("The numbered movie has no frame at the selected timestamp.")
    }
}
