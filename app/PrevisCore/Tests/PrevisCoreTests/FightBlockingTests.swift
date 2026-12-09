import Foundation
@testable import PrevisCore
import Testing

struct FightBlockingTests {
    @Test func pairedMotionSharesTheCueAndKeepsHeldPropsOnTheWrists() throws {
        let catalog = try ContentCatalog.bundled()
        var scene = PrevisScene.make(
            id: "scene",
            name: "Exchange",
            takeID: "take",
            shotID: "shot",
            cameraMarkID: "camera"
        )
        var shot = try #require(scene.shots.first)
        shot.frameCount = 39
        scene.shots = [shot]
        scene.entities = [
            person("first", at: Vec3(0, 0, 1.4), heading: 0),
            person("second", at: Vec3(0.52, 0, -0.88), heading: .pi, scale: 0.69),
            prop("first-prop", for: "first"),
            prop("second-prop", for: "second"),
        ]
        scene.blocking[0].tracks = try FightBlocking.swordExchange.tracks(
            scene: scene, shot: shot, actors: ["first", "second"], first: 2, last: 26, catalog: catalog
        )
        let times = [2, 14, 26].map(FrameGrid.time(ofFrame:))
        for track in scene.blocking[0].tracks {
            #expect(track.marks.first?.time == times[0])
            #expect(track.marks.contains { $0.time == times[1] })
            #expect(track.marks.last?.time == times[2])
        }
        let reopened = try JSONDecoder().decode(PrevisScene.self, from: JSONEncoder().encode(scene))
        #expect(reopened == scene)
        let evaluator = try ShotEvaluator(scene: reopened, shotID: shot.id, catalog: catalog)
        let initial = evaluator.frame(2)
        let cue = evaluator.frame(14)
        let first = try #require(cue.entities.first { $0.id == "first" })
        let second = try #require(cue.entities.first { $0.id == "second" })
        let before = try #require(initial.entities.first { $0.id == "first" })
        #expect((first.position - second.position).length < (before.position - second.position).length)
        for frame in [initial, cue, evaluator.frame(26)] {
            for actor in ["first", "second"] {
                let pose = try #require(frame.entities.first { $0.id == actor })
                let hand = try #require(pose.keypoints.first { $0.name == .rightWrist })
                let sword = try #require(frame.entities.first { $0.id == "\(actor)-prop" })
                #expect((sword.position - hand.position).length < 1e-8)
                #expect(sword.parts.contains { $0.id == "blade" })
            }
        }
        let blades = try ["first", "second"].map { actor in
            let sword = try #require(cue.entities.first { $0.id == "\(actor)-prop" })
            return try #require(sword.parts.first { $0.id == "blade" })
        }
        let contact = blades[0].transform.transform(.zero)
        let base = blades[1].transform.transform(Vec3(0, -0.38, 0))
        let tip = blades[1].transform.transform(Vec3(0, 0.38, 0))
        let distance = (contact.y - base.y) / (tip.y - base.y)
        #expect((0 ... 1).contains(distance), "distance \(distance), blade \(base) through \(tip), contact \(contact)")
        #expect((contact - (base + (tip - base) * distance)).length < 0.025)
    }

    @Test(arguments: FightBlocking.allCases)
    func bothPerformersReachTheCueOnTheExactFrame(_ preset: FightBlocking) throws {
        let catalog = try ContentCatalog.bundled()
        var scene = PrevisScene.make(id: "s", name: "", takeID: "t", shotID: "h", cameraMarkID: "c")
        scene.entities = [person("a", at: .zero, heading: 0), person("b", at: Vec3(2, 0, 0), heading: .pi)]
        let oldMarks = [1, 2, 4, 8, 9].map { frame in
            ActorMark(
                id: "old-\(frame)",
                time: FrameGrid.time(ofFrame: frame),
                hold: 0,
                easeIn: 0,
                easeOut: 0,
                position: Vec3(2, 0, 3),
                gait: .stand
            )
        }
        scene.blocking[0].tracks = [Track(entityID: "a", marks: oldMarks)]
        let tracks = try preset.tracks(
            scene: scene,
            shot: scene.shots[0],
            actors: ["a", "b"],
            first: 2,
            last: 8,
            catalog: catalog
        )
        #expect(tracks.map(\.entityID) == ["a", "b"])
        let retained = tracks[0].marks.filter { $0.id.hasPrefix("old-") }
        #expect(retained == [oldMarks[0], oldMarks[4]])
        for track in tracks {
            let staged = track.marks.filter { !$0.id.hasPrefix("old-") }
            #expect(staged.first?.time == FrameGrid.time(ofFrame: 2))
            #expect(staged.contains { $0.time == FrameGrid.time(ofFrame: 5) })
            #expect(staged.last?.time == FrameGrid.time(ofFrame: 8))
        }
    }

    @Test func propFollowsTheNamedMembersLeftForearmUntilItsOwnMark() throws {
        let catalog = try ContentCatalog.bundled()
        var scene = PrevisScene.make(id: "s", name: "", takeID: "t", shotID: "h", cameraMarkID: "c")
        var group = person("group", at: Vec3(2, 0, 3), heading: 0.9)
        group.formation = Formation(rows: 1, columns: 2, rowSpacing: 1, columnSpacing: 1.2)
        var member = person("member", at: .zero, heading: 0, scale: 0.8)
        member.formationSlot = FormationSlot(formationID: group.id, row: 1, column: 2)
        var held = prop("held", for: member.id)
        held.attachment?.hand = .left
        held.attachment?.offset = Vec3(0, 0.12, 0)
        scene.entities = [held, member, group]
        let mark = ActorMark(
            id: "release",
            time: 1,
            hold: 0,
            easeIn: 0,
            easeOut: 0,
            position: Vec3(4, 1, 2),
            gait: .stand
        )
        scene.blocking[0].tracks = [Track(entityID: held.id, marks: [mark])]
        let evaluator = try ShotEvaluator(scene: scene, shotID: "h", catalog: catalog)
        let before = evaluator.frame(23)
        let actor = try #require(before.entities.first { $0.id == member.id })
        #expect(actor.formationID == group.id)
        let wrist = try #require(actor.keypoints.first { $0.name == .leftWrist })
        let elbow = try #require(actor.keypoints.first { $0.name == .leftElbow })
        let direction = (wrist.position - elbow.position).normalized
        let sword = try #require(before.entities.first { $0.id == held.id })
        #expect((sword.position - wrist.position - direction * 0.12).length < 1e-8)
        #expect(evaluator.frame(24).entities.first { $0.id == held.id }?.position == mark.position)
    }

    @Test func aFormationMemberStartsItsExchangeFromItsSlot() throws {
        let catalog = try ContentCatalog.bundled()
        var scene = PrevisScene.make(id: "s", name: "", takeID: "t", shotID: "h", cameraMarkID: "c")
        scene.shots[0].frameCount = 39
        var group = person("group", at: Vec3(2, 0, 3), heading: 0.9)
        group.formation = Formation(rows: 1, columns: 2, rowSpacing: 1, columnSpacing: 1.2)
        var member = person("member", at: Vec3(2, 0, 3), heading: 0)
        member.formationSlot = FormationSlot(formationID: group.id, row: 1, column: 2)
        scene.entities = [member, group, person("rival", at: Vec3(0, 0, 0), heading: 0)]
        let shot = scene.shots[0]
        let inSlot = try #require(
            ShotEvaluator(scene: scene, shotID: shot.id, catalog: catalog).frame(2).entities
                .first { $0.id == member.id }
        )
        #expect((inSlot.position - member.placement.position).length > 0.3)
        scene.blocking[0].tracks = try FightBlocking.jabCross.tracks(
            scene: scene, shot: shot, actors: [member.id, "rival"], first: 2, last: 26, catalog: catalog
        )
        let staged = try #require(
            ShotEvaluator(scene: scene, shotID: shot.id, catalog: catalog).frame(2).entities
                .first { $0.id == member.id }
        )
        #expect((staged.position - inSlot.position).length < 1e-6)
        #expect(abs(staged.heading - inSlot.heading) < 1e-6)
    }

    @Test func attachmentSavedWithoutAHandStillUsesTheBodyFrame() throws {
        let json = """
        {"version":2,"scenes":[{"id":"s","blocking":[{"id":"t"}],
          "shots":[{"id":"h","blockingTakeID":"t"}],"entities":[
          {"id":"person","assetID":"person.man","placement":{"position":{"x":2,"y":0,"z":3}}},
          {"id":"bag","assetID":"prim.cube","attachment":{"parentID":"person","offset":{"x":1,"y":2,"z":3}}}]}]}
        """
        let document = try JSONDecoder().decode(ShotsDocument.self, from: Data(json.utf8))
        let link = try #require(document.scenes.first?.entities.last?.attachment)
        #expect(link.hand == nil)
        let saved = try JSONEncoder().encode(document)
        let reopened = try JSONDecoder().decode(ShotsDocument.self, from: saved)
        #expect(reopened == document)
        let evaluator = try ShotEvaluator(scene: reopened.scenes[0], shotID: "h", catalog: ContentCatalog.bundled())
        #expect(evaluator.frame(0).entities.last?.position == Vec3(3, 2, 6))
    }

    private func person(_ id: String, at position: Vec3, heading: Double, scale: Double = 1) -> PrevisEntity {
        PrevisEntity(
            id: id, assetID: "person.man", name: id,
            placement: Placement(position: position, heading: heading, scale: scale)
        )
    }

    private func prop(_ id: String, for owner: EntityID) -> PrevisEntity {
        PrevisEntity(
            id: id, assetID: "prop.sword", name: "Sword",
            placement: Placement(position: .zero, heading: 0, scale: 1),
            attachment: EntityAttachment(parentID: owner, offset: .zero, rotation: .identity, hand: .right)
        )
    }
}
