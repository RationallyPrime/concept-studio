import AVFoundation

/// Every part of a scene is rounded to the edit's frame grid on its own. A take can be divided only where its two
/// parts still add up to the length they had, or everything after them would move.
public extension SceneCut {
    /// The source frames that divide a run of one take without changing its length, with the first part's length.
    /// Uses the movie's measured frame times, because frames can be unevenly spaced.
    private func divisions(_ frames: Range<Int>, of times: [CMTime], lasting whole: CMTime) -> [(
        frame: Int, length: CMTime
    )] {
        guard frames.lowerBound >= 0, frames.upperBound < times.count, frames.count > 1 else { return [] }
        func length(_ first: Int, _ end: Int) -> CMTime {
            let count = Self.editFrames(
                CMTimeRange(start: times[first], end: times[end]).duration,
                grid: editFrameDuration
            )
            return CMTimeMultiplyByFloat64(editFrameDuration, multiplier: count)
        }
        return frames.dropFirst().compactMap { frame in
            let first = length(frames.lowerBound, frame)
            return first + length(frame, frames.upperBound) == whole ? (frame, first) : nil
        }
    }

    /// The part under the playhead and the source frame that divides it there. Nil on a part's first frame, where no
    /// movie is playing, and where this take has no frame that keeps the scene's length.
    func split(at time: CMTime) -> (item: Placement, frame: Int)? {
        guard time.isNumeric,
              let item = placements.first(where: { time >= $0.offset && time < $0.offset + $0.duration }),
              item.url != nil, item.issue == nil else { return nil }
        // Half a millisecond allows for a playhead placed from rounded seconds.
        let tick = (((time - item.offset).seconds + 0.0005) / editFrameDuration.seconds).rounded(.down)
        let start = CMTimeMultiplyByFloat64(editFrameDuration, multiplier: tick)
        func distance(_ frame: Int) -> Double {
            abs((item.frameTimes[frame] - item.frameTimes[item.inFrame] - start).seconds)
        }
        return divisions(item.inFrame ..< item.outFrameExclusive, of: item.frameTimes, lasting: item.duration)
            .filter { $0.length == start }
            .min { distance($0.frame) < distance($1.frame) }
            .map { (item, $0.frame) }
    }

    /// Whether `span` can become a part of its own inside `item`, cut off before it, after it or both, with the
    /// parts still adding up to the length `item` had.
    func keepsLength(dividing item: Placement, around span: Range<Int>) -> Bool {
        let times = item.frameTimes
        let cuts = [item.inFrame, span.lowerBound, span.upperBound, item.outFrameExclusive]
        guard cuts == cuts.sorted(), item.inFrame >= 0, item.outFrameExclusive < times.count else { return false }
        let frames = zip(cuts, cuts.dropFirst()).filter { $0 < $1 }.reduce(0.0) { sum, part in
            sum + Self.editFrames(times[part.1] - times[part.0], grid: editFrameDuration)
        }
        return CMTimeMultiplyByFloat64(editFrameDuration, multiplier: frames) == item.duration
    }

    /// Every source frame the cut between two joined parts can move to.
    func positions(between first: Placement, and second: Placement) -> [Int] {
        guard first.outFrameExclusive == second.inFrame else { return [] }
        return divisions(
            first.inFrame ..< second.outFrameExclusive, of: first.frameTimes, lasting: first.duration + second.duration
        ).map(\.frame)
    }
}
