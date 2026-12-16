import Foundation
import PrevisCore

/// Where `CameraLegs` cuts a shot: at the marks that place the camera and move its subjects, timed as the evaluator
/// times them; and how far camera and subject go between cuts.
extension CameraLegs {
    struct Cuts {
        var stretches: [Span]
        var keyed: [Span]
        var jumps: Set<Int> // the first frames past a jump
        var legs: Set<ClosedRange<Int>> // the camera's own legs, from leaving one mark to reaching the next
    }

    /// The stretches between cuts wherever a mark that moves the camera or its subjects holds: the camera's own, the
    /// car's it rides, and its reference subjects'. `keyed` cuts only where the camera is placed, at its own marks and
    /// its car's. A jump to a mark at the same time is cut on both sides, so it is a one-frame stretch of its own.
    static func cuts(of shot: Shot, in scene: PrevisScene, subjects: [EntityID], cameras: [CameraFrame]) -> Cuts {
        let last = cameras.count - 1
        guard last > 0 else {
            return Cuts(stretches: [Span(from: 0, to: 0)], keyed: [Span(from: 0, to: 0)], jumps: [], legs: [])
        }
        let tracks = scene.blocking.first { $0.id == shot.blockingTakeID }?.tracks ?? []
        let held = { (entity: EntityID) in
            marked(
                tracks.filter { $0.entityID == entity }.flatMap(\.marks).map { ($0.time, $0.hold, $0.position) },
                last: last, inward: true
            )
        }
        let camera = marked(shot.camera.marks.map { ($0.time, $0.hold, $0.position) }, last: last) {
            isCut(from: cameras[$0 - 1], to: cameras[$0])
        }
        let car = shot.camera.rig == .carMount ? shot.camera.mountID.map(held) : nil
        let placed = Set([0, last] + camera.frames + (car?.frames ?? []))
        let moved = placed.union(subjects.flatMap { held($0).frames })
        let spans = { (frames: Set<Int>) in
            let sorted = frames.sorted()
            return zip(sorted, sorted.dropFirst()).map { Span(from: $0, to: $1) }
        }
        return Cuts(
            stretches: spans(moved), keyed: spans(placed), jumps: Set(camera.jumps + (car?.jumps ?? [])),
            legs: Set(camera.legs)
        )
    }

    private static func departure(from time: Double, hold: Double, to next: Double) -> Double {
        min(time + hold, max(time, next - Threshold.holdCutShort))
    }

    private static func firstFrame(after time: Double, departing depart: Double) -> Int {
        Int((max(time, depart + Threshold.minimumLegSeconds) * Double(FrameGrid.fps)).rounded(.down)) + 1
    }

    /// The first frame after each camera mark reached at once from the one before, whatever changes there.
    static func instants(of marks: [CameraMark], last: Int) -> [Int] {
        let sorted = marks.sorted { $0.time < $1.time }
        return zip(sorted, sorted.dropFirst()).compactMap { from, to in
            let depart = departure(from: from.time, hold: from.hold, to: to.time)
            guard FrameGrid.frame(atTime: depart) >= FrameGrid.frame(atTime: to.time) else { return nil }
            let past = firstFrame(after: to.time, departing: depart)
            return (1 ... max(1, last)).contains(past) ? past : nil
        }
    }

    /// Whether the picture changes between two neighbouring frames by as much as a named move: another place, angle
    /// or lens.
    static func isCut(from a: CameraFrame, to b: CameraFrame) -> Bool {
        let turns = [turn(a.pan, b.pan), turn(a.tilt, b.tilt), turn(a.roll, b.roll)]
        return length(difference(b.position, a.position)) >= Threshold.minimumTravel
            || turns.contains { abs($0) >= Threshold.minimumTurn }
            || isLensChange(from: a, to: b)
    }

    static func isLensChange(from a: CameraFrame, to b: CameraFrame) -> Bool {
        abs(log(b.focalLength / a.focalLength)) >= Threshold.minimumZoom
    }

    /// Breaks spans where a cut changes the lens, so no leg reports a zoom that never happens. A move or hold that
    /// goes on past any other cut stays one leg.
    static func split(_ spans: [Span], at cuts: [Int]) -> [Span] {
        let parts = spans.flatMap { span -> [Span] in
            var from = span.from, result: [Span] = []
            for cut in cuts where span.from < cut && cut <= span.to {
                if cut - 1 > from { result.append(Span(from: from, to: cut - 1, move: span.move)) }
                from = cut
            }
            if span.to > from { result.append(Span(from: from, to: span.to, move: span.move)) }
            return result
        }
        return parts.isEmpty ? spans : parts
    }

    /// The frames where a track's marks hold, as the evaluator times its legs (`TrackPlan`, after Blockout
    /// `evaluate.ts:66-68`): each mark's time, and the moment it leaves, its hold cut short a tenth of a second before
    /// the next mark. A jump is a crossing to another place, or for the camera to another angle or lens, along a leg
    /// too short to take a frame; it lies between the
    /// last frame before the leg ends and the first after, which the evaluator puts past it. `inward`, for an
    /// entity's track, rounds each time at a mark toward the frames where it is there, up from its arrival and down
    /// from its departure, so a stretch where it stands holds no frame of its travel; the camera's own round to the
    /// nearest frame.
    static func marked(
        _ marks: [(time: Double, hold: Double, position: Vec3)], last: Int, inward: Bool = false,
        turnsAt: (Int) -> Bool = { _ in false }
    ) -> (frames: [Int], jumps: [Int], legs: [ClosedRange<Int>]) {
        let sorted = marks.enumerated().sorted { ($0.element.time, $0.offset) < ($1.element.time, $1.offset) }
            .map(\.element)
        let frame = { (time: Double) in min(max(FrameGrid.frame(atTime: max(time, 0)), 0), last) }
        let at = { (time: Double, way: FloatingPointRoundingRule) in
            inward ? min(max(Int((time * Double(FrameGrid.fps)).rounded(way)), 0), last) : frame(time)
        }
        var frames = sorted.first.map { [at($0.time, .up)] } ?? [], jumps: [Int] = [], legs: [ClosedRange<Int>] = []
        for (from, to) in zip(sorted, sorted.dropFirst()) {
            let depart = departure(from: from.time, hold: from.hold, to: to.time)
            frames += [at(depart, .down), at(to.time, .up)]
            if frame(depart) < frame(to.time) {
                legs.append(frame(depart) ... frame(to.time))
            } else {
                let past = firstFrame(after: to.time, departing: depart)
                if past > 0, past <= last,
                   length(difference(to.position, from.position)) >= Threshold.realMovement || turnsAt(past) {
                    frames += [past - 1, past]
                    jumps.append(past)
                }
            }
        }
        return (frames, jumps, legs)
    }

    /// The span each stretch's relative moves are read over (see `direction`): none where the subject stands still,
    /// so each piece is read on its own; where he moves at all, the camera's whole leg or hold around the stretch,
    /// from one place it was put to the next.
    static func references(_ cuts: Cuts, samples: [Sample]) -> [Span?] {
        cuts.stretches.map { stretch in
            guard subjectTravel(stretch, samples: samples) >= Threshold.standing else { return nil }
            return cuts.keyed.first { $0.from <= stretch.from && stretch.to <= $0.to } ?? stretch
        }
    }

    /// How far the camera goes over a span, leaving out any jump.
    static func pathLength(_ span: Span, samples: [Sample]) -> Double {
        zip(samples[span.from ..< span.to], samples[span.from + 1 ... span.to]).reduce(0) {
            $1.1.jumped ? $0 : $0 + length(difference($1.1.camera.position, $1.0.camera.position))
        }
    }

    /// How far the reference subject itself goes over a span; 0 without one.
    static func subjectTravel(_ span: Span, samples: [Sample]) -> Double {
        zip(samples[span.from ..< span.to], samples[span.from + 1 ... span.to]).reduce(0) { total, step in
            guard let start = step.0.subject, let end = step.1.subject else { return total }
            return total + length(difference(end, start))
        }
    }

    /// Signed actual camera-height change, excluding cut jumps just as path length does.
    static func cameraRise(_ samples: ArraySlice<Sample>) -> Double {
        zip(samples.dropLast(), samples.dropFirst()).reduce(0) { total, step in
            step.1.jumped ? total : total + step.1.camera.position.y - step.0.camera.position.y
        }
    }
}
