import Foundation

/// Every number the camera classifier (`CameraLegs`, `CameraLegCuts`) decides by, in one place. The values are
/// tuned against past misreads pinned in the camera-leg tests, so change one only with a viewing test.
enum Threshold {
    // MARK: What counts as a move

    /// Metres a merged stretch must reach to count as a move rather than a held frame; also the unit travel is weighed
    /// in.
    static let minimumTravel = 0.15
    /// Metres a subject goes over a stretch below which it is standing still.
    static let standing = 0.0001
    /// Radians: the smallest named pan, tilt, roll or orbit, and the unit that makes turn and travel comparable.
    static let minimumTurn = 5.0 * .pi / 180
    /// Log lens ratio: the smallest named zoom (10%), and the least a zoom must reach to ride on another move as
    /// `also`.
    static let minimumZoom = log(1.1)
    /// Metres of camera path (or of relative move, when unkeyed) that is a real movement rather than drift.
    static let realMovement = 0.005
    /// Fraction of its unit below which a planted camera's change is nothing (static), and of `minimumTurn` below
    /// which a free camera's pan is no orbit.
    static let negligibleChange = 0.02

    // MARK: Focus

    /// The share of a focus distance that counts as the same distance.
    static let sameFocus = 0.05
    /// Metres, and the share of the distance, within which an entity is what the camera is focused on.
    static let focusReach = 0.5
    static let focusShare = 0.15

    // MARK: Pieces, runs and brief spans

    /// Frames: a hold or small move shorter than this between or around other moves is not worth naming.
    static let minimumHoldFrames = 6
    /// Frames: the longest stretch judged as one piece, so a path that bends or reverses between marks still shows.
    static let pieceFrames = 12
    /// Stretches join into one run when their speeds are within this factor of each other.
    static let likePaceRatio = 4.0
    /// The camera follows a travelling subject when its path is at least 1/this of the subject's travel (as a
    /// stretch's `travelling` test, and a too-small move's track fallback).
    static let followShare = 4.0
    /// The camera also tracks when its path is at least 1/this of the subject's travel.
    static let alsoTrackShare = 2.0
    /// A move under this many times its minimum is "small" and can be absorbed; so is a travel move under this many
    /// times `minimumTravel` ("slight").
    static let smallMultiple = 3.0

    // MARK: Which move

    /// Metres: a sideways move whose pan turns back toward a point at least this far off is circling it.
    static let circlingDistance = 0.5
    /// Metres: a free camera's sideways move is an orbit if it turns as much as circling something this near would.
    static let orbitRadius = 30.0
    /// A rise this share of the radial change makes a crane rather than a push or pull.
    static let craneShare = 0.8
    /// The camera is overhead when its horizontal distance is below this share of its full offset from the subject.
    static let overheadShare = 0.1
    /// A free camera's pan spins the picture (a roll) when its view is within 1/this of the sum of its two
    /// vertical FOVs from straight up or down.
    static let spinFOVDivisor = 4.0

    // MARK: Speed and amplitude grades

    /// Below the first of each pair a move is slow/small, from the second fast/large.
    struct Grades {
        var slow: Double, fast: Double, small: Double, large: Double

        init(speed: (Double, Double), amplitude: (Double, Double)) {
            (slow, fast) = speed
            (small, large) = amplitude
        }

        func speed(_ rate: Double) -> MoveSpeed {
            rate < slow ? .slow : rate >= fast ? .fast : .medium
        }

        func amplitude(_ amount: Double) -> MoveAmplitude {
            amount < small ? .small : amount >= large ? .large : .medium
        }
    }

    /// Metres per second, and metres, for travel moves.
    static let travel = Grades(speed: (0.4, 1.2), amplitude: (0.75, 3))
    /// Radians per second, and radians, for orbit, pan, tilt and roll.
    static let angle = Grades(speed: (0.25, 0.8), amplitude: (.pi / 12, .pi / 3))
    /// Log lens ratio per second, and log lens ratio, for zooms.
    static let zoom = Grades(speed: (0.15, 0.5), amplitude: (log(1.3), log(2)))

    // MARK: Two frames being the same camera (trims idle frames from a move's speed)

    /// Metres of position.
    static let samePosition = 1e-4
    /// Radians of pan, tilt and roll.
    static let sameAngle = 1e-5
    /// Log lens ratio.
    static let sameLens = 1e-5

    // MARK: Shake

    /// Frames between the samples shake is measured at.
    static let shakeStep = 2
    /// Radians of the largest turn away from the quiet camera: strong from here, slight from `slightShake`.
    static let strongShake = 0.009
    static let slightShake = 0.003

    // MARK: Timing, as the evaluator times a track (`PC/Plans.swift` holds the same two numbers)

    /// Seconds before the next mark by which a hold is cut short.
    static let holdCutShort = 0.1
    /// Seconds: a leg arrives at least this long after it departs.
    static let minimumLegSeconds = 0.001
}
