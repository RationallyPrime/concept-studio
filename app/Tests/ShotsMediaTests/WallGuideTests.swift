import PrevisCore
@testable import ShotsMedia
import Testing

@MainActor
struct WallGuideTests {
    @Test(arguments: [SetPiece.Kind.curvedWall, .crenellatedWall])
    func aWallOccludesTheActorInPoseAndLayoutGuides(kind: SetPiece.Kind) throws {
        let catalog = try ContentCatalog.bundled()
        var scene = ShotsSamples.twoPersonWalk(small: true).scenes[0]
        let shot = scene.shots[0]
        scene.blocking[0].tracks = []
        let actor = PrevisEntity(
            id: "actor", assetID: "person.man", name: "Actor",
            placement: Placement(position: .zero, heading: 0, scale: 1)
        )
        scene.entities = [actor]
        let open = try ShotEvaluator(scene: scene, shotID: shot.id, catalog: catalog)
        let visible = open.frame(0)
        #expect(try open.firstPoseFrame(of: actor.id) == 0)
        let piece = SetPiece.standard(kind, inPlate: false)
        scene.entities.append(PrevisEntity(
            id: "wall", assetID: piece.assetID, name: "Wall",
            placement: Placement(position: Vec3(0, 0, 2), heading: 0, scale: 1), setPiece: piece
        ))
        let blocked = try ShotEvaluator(scene: scene, shotID: shot.id, catalog: catalog)
        let hidden = blocked.frame(0)
        #expect(try blocked.firstPoseFrame(of: actor.id) == nil)
        let nose = try #require(visible.entities[0].keypoints.first { $0.name == .nose })
        let size = visible.canvas.pixelSize
        let pixel = try #require(visible.camera.project(nose.position, size: size))
        for draw in [PassDrawing.drawPose, PassDrawing.drawLayout] {
            let before = try Pixels(PassDrawing.image(size: size) { draw(visible, $0) })
            let behind = try Pixels(PassDrawing.image(size: size) { draw(hidden, $0) })
            #expect(behind.differs(from: before, at: pixel))
            #expect(behind.rgb(Int(pixel.x), Int(pixel.y)) == behind.rgb(0, 0))
        }
    }
}
