import Foundation

/// Table props use metres, with the cup anchored at its base and the spoon at the grip.
enum Tableware {
    private static func part(_ id: String, _ shape: PartShape, _ position: Vec3, _ color: RGB) -> PartSpec {
        PartSpec(id: id, shape: shape, position: position, rotation: .zero, color: color)
    }

    static let cupParts: [PartSpec] = {
        let porcelain = RGB(hex: "#F6E8CB")
        return [
            part("body", .cylinder(radius: 0.058, height: 0.11), Vec3(0, 0.055, 0), porcelain),
            part("drink", .cylinder(radius: 0.051, height: 0.002), Vec3(0, 0.11, 0), RGB(hex: "#492C1C")),
            part("upper", .box(size: Vec3(0.04, 0.012, 0.012)), Vec3(0.074, 0.093, 0), porcelain),
            part("lower", .box(size: Vec3(0.04, 0.012, 0.012)), Vec3(0.074, 0.032, 0), porcelain),
            part("grip", .box(size: Vec3(0.012, 0.072, 0.012)), Vec3(0.094, 0.062, 0), porcelain),
        ]
    }()

    static let spoon: AssetSpec = {
        let steel = RGB(hex: "#A8B4C4")
        return AssetSpec(
            id: "prop.spoon", name: "Spoon", category: "props", height: 0.2, footprint: 0.03,
            speedScale: 1, motion: "static", promptNoun: "a teaspoon", parts: [
                part("stem", .cylinder(radius: 0.005, height: 0.17), Vec3(0, -0.035, 0), steel),
                part("bowl", .capsule(radius: 0.014, length: 0.018), Vec3(0, -0.128, 0), steel),
            ]
        )
    }()

    /// Keep the stirring hand at cup height. The second gesture begins in the same pose so the two can be chained.
    static let motions: [MotionPreset] = {
        func pose(angle: Double, push: Double) -> [Joint: Double] {
            var joints = reach(
                right: true,
                forward: 0.39 + 0.028 * sin(angle),
                sideways: 0.028 * cos(angle),
                drop: 0.10
            )
            let other = reach(right: false, forward: 0.29 + 0.21 * push, sideways: 0.08 + 0.09 * push, drop: 0.19)
            joints.merge(other) { old, _ in old }
            joints[.headX] = 0.16
            return joints
        }
        let turns = 3.0
        let stir = (0 ... 32).map { index in
            let t = Double(index) / 32
            return MotionKeyframe(t: t * 4, joints: pose(angle: t * turns * 2 * .pi, push: 0))
        }
        let slide = (0 ... 16).map { index in
            let t = Double(index) / 16
            return MotionKeyframe(t: t * 2.25, joints: pose(angle: 0, push: t * t * (3 - 2 * t)))
        }
        return [
            MotionPreset(
                id: "stir-cup",
                name: "Stir cup",
                category: "gesture",
                duration: 4,
                loop: false,
                keyframes: stir
            ),
            MotionPreset(
                id: "slide-cup",
                name: "Slide cup",
                category: "gesture",
                duration: 2.25,
                loop: false,
                keyframes: slide
            ),
        ]
    }()

    /// Solve the shoulder and elbow of the two-link arm. Distances refer to the standard woman rig.
    private static func reach(right: Bool, forward: Double, sideways: Double, drop: Double) -> [Joint: Double] {
        let proportions = PersonRig.Proportions(catalogHeight: 1.65)
        let a = proportions.upperArm, b = proportions.lowerArm
        let d2 = forward * forward + drop * drop + sideways * sideways
        let elbow = acos(min(1, max(-1, (d2 - a * a - b * b) / (2 * a * b))))
        let roll = asin(min(1, max(-1, sideways / (a + b * cos(elbow)))))
        let shoulder = atan2(forward, drop) - atan2(b * sin(elbow), (a + b * cos(elbow)) * cos(roll))
        return right ? [.shoulderRX: -shoulder, .shoulderRZ: roll, .elbowR: elbow]
            : [.shoulderLX: -shoulder, .shoulderLZ: -roll, .elbowL: elbow]
    }
}
