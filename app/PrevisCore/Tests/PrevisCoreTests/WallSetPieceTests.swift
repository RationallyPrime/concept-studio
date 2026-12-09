import Foundation
@testable import PrevisCore
import Testing

struct WallSetPieceTests {
    private func wall(_ piece: SetPiece, at position: Vec3 = .zero, heading: Double = 0, scale: Double = 1)
        -> PrevisEntity {
        PrevisEntity(
            id: "wall", assetID: piece.assetID, name: "Boundary",
            placement: Placement(position: position, heading: heading, scale: scale), setPiece: piece
        )
    }

    @Test func rotatedAndScaledArcBlocksAlongTheBendAndLeavesTheGroundWalkable() {
        let radius = 10.0
        let piece = SetPiece(
            kind: .curvedWall,
            size: Vec3(.pi * radius, 3, 0.08),
            steps: 0,
            inPlate: true,
            wallSweep: .pi
        )
        let position = Vec3(4, 0, -7), heading = 0.33, scale = 1.4
        let surfaces = SetSurfaces(entities: [wall(piece, at: position, heading: heading, scale: scale)])
        let world = Mat4.node(position, Vec3(0, heading, 0)) * Mat4.scale(scale)
        // The join between two panels, inside the last near-perpendicular panel, and the middle of the wall.
        for degrees in [82.5, 88, 0, -88] {
            let angle = degrees * .pi / 180
            let inside = world.transform(Vec3(radius * sin(angle), 0, radius * (1 - cos(angle))))
            #expect(surfaces.blocker(x: inside.x, y: 0, z: inside.z) == "wall")
            #expect(surfaces.floor(x: inside.x, z: inside.z) == 0)
            #expect(surfaces.support(x: inside.x, z: inside.z) == nil)
            let clear = world.transform(Vec3((radius + 0.2) * sin(angle), 0, radius - (radius + 0.2) * cos(angle)))
            #expect(surfaces.blocker(x: clear.x, y: 0, z: clear.z) == nil)
        }
    }

    @Test func merlonsEndAtAuthoredHeightAndLeaveGapsAboveTheBody() throws {
        let piece = SetPiece(kind: .crenellatedWall, size: Vec3(6, 3, 0.4), steps: 0, inPlate: false)
        let surfaces = SetSurfaces(entities: [wall(piece)])
        // A 6 m wall has a merlon at x = 0.75 m and a gap at its midpoint.
        #expect(surfaces.blocker(x: 0, y: 0, z: 0) == "wall")
        #expect(surfaces.blocker(x: 0, y: 2.5, z: 0) == nil)
        #expect(surfaces.blocker(x: 0.75, y: 2.5, z: 0) == "wall")
        #expect(surfaces.floor(x: 0.75, z: 0) == 0)
        #expect(surfaces.support(x: 0.75, z: 0) == nil)
        let tops = piece.parts().compactMap { part -> Double? in
            guard case let .box(size) = part.shape else { return nil }
            return part.position.y + size.y / 2
        }
        let highest = try #require(tops.max())
        #expect(abs(highest - 3) < 1e-9)
    }

    @Test func oldWallDocumentsKeepTheirSizeAndAZeroSweepRestoresTheFlatFootprint() throws {
        let old = #"{"kind":"wall","size":{"x":8,"y":5,"z":0.4},"steps":0,"inPlate":true}"#
        let straight = try JSONDecoder().decode(SetPiece.self, from: Data(old.utf8))
        var curve = straight
        curve.kind = .curvedWall
        #expect(straight.kind == .wall && straight.inPlate)
        #expect(straight.size == Vec3(8, 5, 0.4) && straight.wallSweep == 0)
        #expect(curve.parts().map(\.shape) == straight.parts().map(\.shape))
        #expect(curve.parts().map(\.position) == straight.parts().map(\.position))
        #expect(SetPiece.standard(.curvedWall, inPlate: false).wallSweep == .pi / 2)
    }

    @Test func blockingByACurvedWallUsesItsEndsAndItsActualTop() throws {
        var scene = ShotsSamples.plateStaging().scenes[0]
        let piece = SetPiece(kind: .curvedWall, size: Vec3(8 * .pi, 3, 0.4), steps: 0, inPlate: true, wallSweep: .pi)
        scene.entities.append(wall(piece, at: Vec3(0, 0, -24)))
        let catalog = try ContentCatalog.bundled()
        let brief = BlockingBrief(shot: "Wall", characters: [
            .init(name: "Near", frameX: 0.8, relation: .inFrontOf, piece: "Boundary"),
            .init(name: "Far", frameX: 0.8, relation: .behind, piece: "Boundary"),
            .init(name: "Above", frameX: 0.8, relation: .on, piece: "Boundary"),
        ])
        let result = try BlockingSolver.apply(brief, to: &scene, catalog: catalog)
        let frame = try ShotEvaluator(scene: scene, shotID: result.shotID, catalog: catalog).frame(0)
        let near = try #require(frame.entities.first { $0.name == "Near" })
        let far = try #require(frame.entities.first { $0.name == "Far" })
        let above = try #require(frame.entities.first { $0.name == "Above" })
        #expect(near.position.z > -16 && far.position.z < -24.4)
        #expect(above.position.y == 3)
        // The arc has its centre at (0, -16) and an 8 m radius.
        #expect(abs(hypot(above.position.x, above.position.z + 16) - 8) < 0.2)
    }

    @Test func invalidCurveIsReportedOnItsWall() throws {
        var doc = ShotsSamples.plateStaging()
        var piece = SetPiece.standard(.curvedWall, inPlate: true)
        piece.wallSweep = 2 * .pi
        doc.scenes[0].entities.append(wall(piece))
        let problems = try ShotsValidation.problems(in: doc, catalog: ContentCatalog.bundled())
        #expect(problems.contains { $0.entityID == "wall" && $0.severity == .error && $0.message.contains("180") })
    }
}
