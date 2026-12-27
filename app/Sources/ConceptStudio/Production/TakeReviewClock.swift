import AVFoundation
import PrevisCore

/// Source presentation timestamps and the shot time at which the first source sample appears.
struct TakeReviewTiming {
    let shotStart: CMTime
    let timeline: VideoTimeline

    private var matchesShotClock = false
    private var shotEnd: CMTime {
        if matchesShotClock { return shotStart + Self.shotTime(timeline.times.count) }
        return shotStart + timeline.end - timeline.times[0]
    }

    var endFrameExclusive: Int {
        Int(shotEnd.convertScale(Int32(FrameGrid.fps), method: .roundTowardPositiveInfinity).value)
    }

    func sourceTime(at frame: Int) -> CMTime? {
        let shotTime = Self.shotTime(frame)
        guard shotTime >= shotStart, shotTime < shotEnd else { return nil }
        if matchesShotClock {
            // A source PTS rounded up to milliseconds can fall just after the ideal
            // shot tick. Seeking to that tick would show the preceding sample.
            let offset = shotTime - shotStart
            let index = offset.convertScale(Int32(FrameGrid.fps), method: .roundTowardZero)
            if index == offset { return timeline.times[Int(index.value)] }
        }
        return timeline.times[0] + shotTime - shotStart
    }

    /// The frame containing this instant. Seeking to its PTS avoids rounding into the following frame.
    func presentationTime(at frame: Int) -> CMTime? {
        guard let target = sourceTime(at: frame) else { return nil }
        let times = timeline.times
        var low = 0, high = times.count
        while low < high {
            let mid = low + (high - low) / 2
            if times[mid] <= target { low = mid + 1 } else { high = mid }
        }
        return times[max(0, low - 1)]
    }

    static func shotTime(_ frame: Int) -> CMTime {
        CMTime(value: Int64(frame), timescale: Int32(FrameGrid.fps))
    }

    init?(shotStart: CMTime, timeline: VideoTimeline) {
        guard shotStart.isNumeric, shotStart >= .zero, let first = timeline.times.first, first.isNumeric,
              let last = timeline.times.last, timeline.end > last else { return nil }
        self.shotStart = shotStart
        self.timeline = timeline
    }

    init?(media: TakeMedia) {
        let scale: Int32 = 600_000_000
        guard let first = media.presentationTimes.first,
              media.presentationTimes.count == media.frameCount, media.durationSeconds > 0 else { return nil }
        let timeline = VideoTimeline(
            times: media.presentationTimes.map { CMTime(seconds: $0, preferredTimescale: scale) },
            end: CMTime(seconds: first + media.durationSeconds, preferredTimescale: scale)
        )
        self.init(shotStart: CMTime(seconds: media.startSeconds, preferredTimescale: scale), timeline: timeline)
        // A millisecond-rounded track end can spill into a phantom frame. Keep the measured
        // timeline for editing, but mark only real frames on a verified shot clock.
        matchesShotClock = media.matchesClock(count: media.frameCount, fps: FrameGrid.fps, startingAt: first)
    }
}

extension TakeMedia {
    /// Where this movie really presents a frame. Containers may round it to milliseconds, past the ideal tick.
    func time(ofFrame frame: Int) -> CMTime {
        TakeReviewTiming(media: self)?.presentationTime(at: frame) ?? TakeReviewTiming.shotTime(frame)
    }

    /// Where this movie presents its own nth frame, at any frame rate. A coarse timescale can land on the one before.
    func time(ofSourceFrame index: Int) -> CMTime {
        guard presentationTimes.indices.contains(index) else { return time(ofFrame: index) }
        return CMTime(seconds: presentationTimes[index], preferredTimescale: 600_000_000)
    }
}

enum TakeReviewMode: String, CaseIterable {
    case sideBySide = "Side by side", flip = "Flip", one = "One"
}

@MainActor @Observable
final class TakeReviewClock {
    struct Reel {
        let id: UUID
        @MainActor var url: URL? {
            (player.currentItem?.asset as? AVURLAsset)?.url
        }

        let timing: TakeReviewTiming
        let player: AVPlayer
        let audioTracks: Int

        init(id: UUID, url: URL, timing: TakeReviewTiming, audioTracks: Int = 0) {
            self.init(id: id, item: AVPlayerItem(url: url), timing: timing, audioTracks: audioTracks)
        }

        init(id: UUID, item: AVPlayerItem, timing: TakeReviewTiming, audioTracks: Int) {
            self.id = id
            self.timing = timing
            self.audioTracks = audioTracks
            player = AVPlayer(playerItem: item)
            player.automaticallyWaitsToMinimizeStalling = false
            player.isMuted = true
            player.actionAtItemEnd = .pause
            player.currentItem?.forwardPlaybackEndTime = timing.timeline.end
        }

        @MainActor var ready: Bool {
            player.status == .readyToPlay && player.currentItem?.status == .readyToPlay
        }

        /// A seek can complete while AVPlayer is still loading. Scheduling a host-time
        /// start in that state raises an Objective-C exception.
        @MainActor func waitUntilReady() async -> Bool {
            guard let item = player.currentItem else { return false }
            if ready { return true }
            let (changes, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let playerStatus = player.observe(\.status, options: [.initial, .new]) { _, _ in signal.yield(()) }
            let itemStatus = item.observe(\.status, options: [.new]) { _, _ in signal.yield(()) }
            defer {
                playerStatus.invalidate()
                itemStatus.invalidate()
            }
            for await _ in changes {
                guard !Task.isCancelled, player.currentItem === item,
                      player.status != .failed, item.status != .failed else { return false }
                if ready { return true }
            }
            return false
        }
    }

    private(set) var reels: [Reel] = []
    private(set) var frame = 0
    private(set) var frameCount = 1
    private(set) var marked = 0 ..< 1
    private(set) var playing = false
    private(set) var halfSpeed = false
    private(set) var looping = false
    var mode = TakeReviewMode.sideBySide

    var playbackRate: Float {
        halfSpeed ? 0.5 : 1.0
    }

    var loopWindow: Range<Int> {
        marked.count > 1 ? marked : 0 ..< frameCount
    }

    func toggleHalfSpeed() {
        let wasPlaying = playing
        halfSpeed.toggle()
        if wasPlaying {
            pause()
            toggle()
        }
    }

    func toggleLooping() {
        looping.toggle()
    }

    /// The blocking moment being checked. The readout counts frames from it.
    private(set) var cue: TakeCue?
    var selected: UUID?
    var displayedReels: [Reel] {
        mode == .sideBySide ? reels : reels.filter { $0.id == selected }
    }

    func flip() {
        selected = reels.first { $0.id != selected }?.id ?? selected
    }

    struct AudioTrack: Hashable {
        let reel: UUID
        /// Only cut comparisons play every stream together. Ordinary take review selects one.
        let index: Int?
    }

    private(set) var audible: AudioTrack?
    @ObservationIgnored private var movement: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var trackObservations: [NSKeyValueObservation] = []

    func configure(_ pair: [Reel], plannedFrames: Int) {
        pause()
        // The review pickers publish the same pair again after opening a returned child.
        let samePair = !reels.isEmpty && reels.map(\.id) == pair.map(\.id)
        reels = pair
        trackObservations = pair.compactMap { reel in
            reel.player.currentItem?.observe(\.tracks, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    listen(to: audible)
                }
            }
        }
        if !pair.contains(where: { $0.id == selected }) { selected = pair.first?.id }
        if pair.count == 1 { mode = .one }
        frameCount = max(1, plannedFrames, pair.map(\.timing.endFrameExclusive).max() ?? 0)
        marked = min(marked.lowerBound, frameCount - 1) ..< min(marked.upperBound, frameCount)
        listen(to: samePair ? audible : pair.first { $0.audioTracks > 0 }.map { AudioTrack(reel: $0.id, index: 0) })
        scrub(to: frame)
    }

    /// A collected repair opens on its first changed frame and plays its own soundtrack.
    func compareRepair(parent: Reel, child: Reel, frames: Range<Int>, plannedFrames: Int) {
        configure([parent, child], plannedFrames: plannedFrames)
        selected = child.id
        mode = .sideBySide
        markIn(at: frames.lowerBound)
        markOut(at: frames.upperBound - 1)
        scrub(to: frames.lowerBound)
        listen(to: child.audioTracks > 0 ? .init(reel: child.id, index: 0) : nil)
    }

    func listen(to track: AudioTrack?) {
        audible = track
        for reel in reels {
            // Mute before changing the stream, including when switching from B back to A.
            reel.player.isMuted = true
        }
        guard let track, let reel = reels.first(where: { $0.id == track.reel }) else { return }
        let streams = (reel.player.currentItem?.tracks ?? []).filter { $0.assetTrack?.mediaType == .audio }
        guard let selection = track.index else {
            for stream in streams {
                stream.isEnabled = true
            }
            reel.player.isMuted = reel.audioTracks == 0
            return
        }
        for (index, stream) in streams.enumerated() {
            stream.isEnabled = index == selection
        }
        // The item may still be loading. toggle() reapplies the selection after awaiting its initial seek.
        let singleStream = reel.audioTracks == 1 && selection == 0
        reel.player.isMuted = !singleStream && !streams.indices.contains(selection)
    }

    func check(_ cue: TakeCue?) {
        self.cue = cue
        if let cue { scrub(to: cue.frame) }
    }

    /// How far the playhead is from the cue, in shot frames.
    var cueOffset: String? {
        guard let cue else { return nil }
        let delta = frame - cue.frame
        guard delta != 0 else { return "on \(cue.label)" }
        return "\(abs(delta)) \(abs(delta) == 1 ? "frame" : "frames") \(delta > 0 ? "after" : "before") \(cue.label)"
    }

    func markIn(at target: Int) {
        let start = min(max(0, target), frameCount - 1)
        marked = start ..< max(start + 1, marked.upperBound)
    }

    func markOut(at target: Int) {
        let last = min(max(0, target), frameCount - 1)
        marked = min(marked.lowerBound, last) ..< (last + 1)
    }

    func step(_ delta: Int) {
        scrub(to: frame + delta)
    }

    func scrub(to target: Int) {
        pause()
        frame = min(max(0, target), frameCount - 1)
        for reel in reels {
            if let time = reel.timing.presentationTime(at: frame) {
                reel.player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
            }
        }
    }

    func pause() {
        generation += 1
        movement?.cancel()
        movement = nil
        for reel in reels {
            reel.player.pause()
            reel.player.currentItem?.cancelPendingSeeks()
        }
        playing = false
    }

    /// Restart playback from the marked span's start when marked, or from frame 0.
    func replay() {
        guard !reels.isEmpty else { return }
        let start = marked.count > 1 ? marked.lowerBound : 0
        scrub(to: start)
        toggle()
    }

    func toggle() {
        guard !playing else { scrub(to: frame); return }
        guard !reels.isEmpty else { return }
        pause()
        if looping {
            let window = loopWindow
            if frame < window.lowerBound || frame >= window.upperBound - 1 {
                frame = window.lowerBound
            }
        } else if frame == frameCount - 1 {
            frame = 0
        }
        let revision = generation, startFrame = frame, rate = playbackRate
        playing = true
        movement = Task { [weak self] in
            guard let self, revision == generation else { return }
            @MainActor func startSegment(from segmentStart: Int) async -> CMTime? {
                for reel in reels {
                    let ready = await reel.waitUntilReady()
                    guard revision == generation else { return nil }
                    guard ready else { pause(); return nil }
                    let time = reel.timing.sourceTime(at: segmentStart) ?? reel.timing.timeline.times[0]
                    let completed = await reel.player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
                    guard revision == generation else { return nil }
                    guard completed else { pause(); return nil }
                }
                // A previously sought reel can fail while the other is loading.
                guard !reels.contains(where: { !$0.ready }) else { pause(); return nil }
                listen(to: audible)
                // Delay by one shot frame so both scheduled starts reach the media server before the shared deadline.
                let clock = CMClockGetHostTimeClock()
                let anchor = CMClockGetTime(clock) + TakeReviewTiming.shotTime(1)
                let shotTime = TakeReviewTiming.shotTime(segmentStart)
                for reel in reels {
                    if let source = reel.timing.sourceTime(at: segmentStart) {
                        reel.player.setRate(rate, time: source, atHostTime: anchor)
                    } else if shotTime < reel.timing.shotStart {
                        let delaySeconds = (reel.timing.shotStart - shotTime).seconds / Double(rate)
                        reel.player.setRate(
                            rate,
                            time: reel.timing.timeline.times[0],
                            atHostTime: anchor + CMTime(seconds: delaySeconds, preferredTimescale: 600_000_000)
                        )
                    }
                }
                return anchor
            }

            let clock = CMClockGetHostTimeClock()
            var segmentStart = startFrame
            guard var anchor = await startSegment(from: segmentStart) else { return }
            while revision == generation {
                let elapsedSeconds = (CMClockGetTime(clock) - anchor).seconds * Double(rate)
                let elapsedFrames = max(0, Int(floor(elapsedSeconds * Double(FrameGrid.fps))))
                let current = segmentStart + elapsedFrames
                let endFrame = looping ? loopWindow.upperBound : frameCount
                if current >= endFrame {
                    if looping {
                        segmentStart = loopWindow.lowerBound
                        frame = segmentStart
                        guard let nextAnchor = await startSegment(from: segmentStart) else { return }
                        anchor = nextAnchor
                        continue
                    } else {
                        scrub(to: frameCount - 1)
                        return
                    }
                }
                frame = current
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
    }
}
