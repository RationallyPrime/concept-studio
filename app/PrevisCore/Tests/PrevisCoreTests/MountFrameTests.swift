@testable import PrevisCore
import Testing

/// A camera mark riding a mount is stored in the mount's frame. Numbers are worked by hand.
struct MountFrameTests {
    private func close(_ a: Vec3, _ b: Vec3) -> Bool {
        abs(a.x - b.x) < 1e-9 && abs(a.y - b.y) < 1e-9 && abs(a.z - b.z) < 1e-9
    }

    @Test
    func aMountTurnedAQuarterWithAHeightDifferenceConvertsToTheHandComputedFrame() {
        // Mount at (10, 2, 5) heading pi/2 (cos 0, sin 1); world point (13, 7, 9): dx 3, dz 4, dy 5.
        // x = dx cos - dz sin = -4, z = dx sin + dz cos = 3, y = 5.
        let mount = MountFrame(position: Vec3(10, 2, 5), heading: .pi / 2)
        #expect(close(mount.local(Vec3(13, 7, 9)), Vec3(-4, 5, 3)))
        // A half turn flips both horizontal offsets: heading pi, world (13, -1, 9) gives (-3, -3, -4).
        #expect(close(MountFrame(position: Vec3(10, 2, 5), heading: .pi).local(Vec3(13, -1, 9)), Vec3(-3, -3, -4)))
    }

    @Test
    func theMountFrameAndItsWorldFrameAreInverses() {
        let mount = MountFrame(position: Vec3(10, 2, 5), heading: 0.7)
        let world = Vec3(13, 7, 9)
        #expect(close(mount.world(mount.local(world)), world))
    }

    @Test
    func aBoardingOffsetIsTheMarkInTheVehiclesFrame() {
        let mark = ActorMark(
            id: "mark_000000000001", time: 0, hold: 0, easeIn: 0, easeOut: 0,
            position: Vec3(13, 7, 9), gait: .stand, arriveHeading: 1.0
        )
        let offset = Boarding.offset(of: mark, from: Vec3(10, 2, 5), heading: .pi / 2)
        #expect(abs(offset.x - -4) < 1e-9 && abs(offset.y - 5) < 1e-9 && abs(offset.z - 3) < 1e-9)
        #expect(abs(offset.rotY - (1.0 - .pi / 2)) < 1e-9)
    }
}
