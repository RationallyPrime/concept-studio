import AVFoundation

/// Every part of a scene is rounded to the edit's frame grid on its own. A take at another frame rate can be divided
/// only where its two parts still add up to the length they had, or everything after them would move.
extension SceneCut {
    /// A length rounded to whole edit frames. Exactly half, as in an odd run of 48 fps frames, always rounds up.
    static func editFrames(_ length: Double) -> Int {
        max(1, Int((length + 0.01).rounded()))
    }

    /// Whether `count` source frames divide at `frame` into parts of exactly `first` and `second` edit frames.
    private func divides(_ count: Int, at frame: Int, seconds: Double, into first: Int, _ second: Int) -> Bool {
        func lasts(_ frames: Int, _ wanted: Int) -> Bool {
            let length = seconds * Double(frames) / Double(count) / editFrameDuration.seconds
            // Refuse a length so close to the rounding point that the movie's own clock could tip it either way.
            return [-0.001, 0.001].allSatisfy { Self.editFrames(length + $0) == wanted }
        }
        return frame > 0 && frame < count && lasts(frame, first) && lasts(count - frame, second)
    }

    private func editFrames(_ time: CMTime) -> Int {
        Int((time.seconds / editFrameDuration.seconds).rounded())
    }

    /// The part under the playhead and the source frame that divides it there. Nil on a part's first frame, where no
    /// movie is playing, and where this take has no frame that keeps the scene's length.
    public func split(at time: CMTime) -> (item: Placement, frame: Int)? {
        guard time.isNumeric,
              let item = placements.first(where: { time >= $0.offset && time < $0.offset + $0.duration }),
              item.url != nil, item.issue == nil else { return nil }
        // Half a millisecond allows for a playhead placed from rounded seconds.
        let first = Int((((time - item.offset).seconds + 0.0005) / editFrameDuration.seconds).rounded(.down))
        let whole = editFrames(item.duration), count = item.outFrameExclusive - item.inFrame
        guard first > 0, first < whole else { return nil }
        let exact = Double(first * count) / Double(whole)
        let nearest = (Int(exact) - 1 ... Int(exact) + 2).sorted { abs(Double($0) - exact) < abs(Double($1) - exact) }
        return nearest.first {
            divides(count, at: $0, seconds: item.range.duration.seconds, into: first, whole - first)
        }.map { (item, item.inFrame + $0) }
    }

    /// Every source frame the cut between two joined parts can move to.
    public func positions(between first: Placement, and second: Placement) -> [Int] {
        guard first.outFrameExclusive == second.inFrame else { return [] }
        let count = second.outFrameExclusive - first.inFrame
        let whole = editFrames(first.duration + second.duration)
        let seconds = (first.range.duration + second.range.duration).seconds
        return (1 ..< count).filter { frame in
            let exact = Double(frame * whole) / Double(count)
            return Set([Int(exact), Int(exact) + 1]).contains { part in
                part > 0 && part < whole && divides(count, at: frame, seconds: seconds, into: part, whole - part)
            }
        }.map { first.inFrame + $0 }
    }
}
