import Foundation
@testable import PrevisCore
import Testing

struct TablewareTests {
    @Test func seatedMotionSurvivesHoldsAndSharedShortCuts() throws {
        let catalog = try ContentCatalog.bundled()
        for id in ["prop.cup", "prop.spoon"] {
            #expect(catalog.starter.assets.contains(id))
            #expect(catalog.assets.filter { $0.id == id }.count == 1)
            #expect(catalog.asset(id)?.parts?.isEmpty == false)
        }
        var scene = try #require(ShotsSamples.twoPersonWalk().scenes.first)
        let actor = try #require(scene.entities.first { $0.assetID == "person.woman" })
        let mark = ActorMark(
            id: "seat", time: 0, hold: 0, easeIn: 0, easeOut: 0, position: .zero, gait: .sit, arriveHeading: 0
        )
        var track = try Motions.apply(
            "stir-cup", to: actor, track: Track(entityID: actor.id, marks: [mark]), at: 0, catalog: catalog
        )
        track.marks[track.marks.count - 1].hold = 3
        track = try Motions.apply("slide-cup", to: actor, track: track, at: 7, catalog: catalog)
        scene.blocking[0].tracks = [track]
        var long = scene.shots[0]
        long.id = "long"
        long.frameCount = 362
        scene.shots[0].frameCount = 124
        scene.shots.append(long)
        let short = try ShotEvaluator(scene: scene, shotID: scene.shots[0].id, catalog: catalog)
        #expect(!short.warnings().contains { $0.message.contains("after the shot ends") })
        let evaluator = try ShotEvaluator(scene: scene, shotID: long.id, catalog: catalog)
        func pose(_ frame: Int) throws -> EntityFrame {
            try #require(evaluator.frame(frame).entities.first { $0.id == actor.id })
        }
        for index in 0 ... 360 {
            let frame = try pose(index)
            #expect(frame.gait == .sit)
            #expect(frame.heading == 0)
        }
        let start = try pose(0), stirring = try pose(24), stop = try pose(96), held = try pose(168), end = try pose(360)
        #expect(start.joints != stirring.joints)
        #expect(stop.keypoints == held.keypoints)
        #expect(held.joints[.elbowL] != end.joints[.elbowL])
        #expect(held.joints[.elbowR] == end.joints[.elbowR])
    }
}
