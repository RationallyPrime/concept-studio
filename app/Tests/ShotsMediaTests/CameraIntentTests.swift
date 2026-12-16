import Foundation
import PrevisCore
@testable import ShotsMedia
import Testing

/// A cut or a focus distance the director sets on the camera's marks has to reach the prompt writer.
@Suite("camera cuts and focus in the prompt facts")
struct CameraIntentTests {
    enum Change: CaseIterable { case place, angle, lens }

    private func facts(_ scene: PrevisScene) throws -> PromptFacts {
        try ShotPromptCompiler.facts(scene: scene, shotID: scene.shots[0].id, catalog: ContentCatalog.bundled())
    }

    @Test(arguments: Change.allCases)
    func twoMarksAtTheSameTimeAreACutNotAHoldOrAMove(_ change: Change) throws {
        let home = Vec3(0, 1.6, 5)
        func second(_ time: Double) -> CameraMark {
            switch change {
            case .place: mark(time, at: Vec3(4, 1.6, 2), pan: 1.1)
            case .angle: mark(time, at: home, pan: 1.1)
            case .lens: mark(time, at: home, focalLength: 85)
            }
        }
        var after = second(2)
        after.id = "cam_after"
        let scene = try shotScene(
            frames: 97, marks: [mark(0, at: home), mark(2, at: home), after, second(4)],
            subject: ("person.man", [(0, .zero)])
        )
        let facts = try facts(scene)
        let cut = try #require(facts.cameraCuts?.first)
        #expect(facts.cameraCuts?.count == 1 && abs(cut - 2) <= 1.5 / 24)
        let frame = FrameGrid.frame(atTime: cut)
        let legs = facts.cameraLegs
        #expect(legs.allSatisfy { $0.move == .static && $0.focalLength.first == $0.focalLength.last }, "\(legs)")
        #expect(legs.map(\.fromFrame) == (change == .lens ? [0, frame] : [0]))
        #expect(legs.map(\.toFrame) == (change == .lens ? [frame - 1, 96] : [96]))
        #expect(ShotPromptCompiler.header(facts).contains("Picture 2 (from Shot 2)"))
        #expect(try facts.modelFactsJSON().contains("cameraCuts"))
    }

    @Test func aFastPanOverSeveralFramesIsStillAPan() throws {
        let place = Vec3(0, 1.6, 5)
        let facts = try facts(shotScene(frames: 97, marks: [
            mark(0, at: place, hold: 2), mark(2.25, at: place, pan: 1.1), mark(4, at: place, pan: 1.1),
        ]))
        #expect(facts.cameraCuts == nil)
        #expect(facts.cameraLegs.contains { $0.move == .panLeft && $0.speed == .fast }, "\(facts.cameraLegs)")
        #expect(ShotPromptCompiler.header(facts).contains("Picture 2 (from Shot 1)"))
    }

    /// Focus rests on the man, then goes to the table behind him, which the writer can only name once it is a subject.
    @Test func aFocusPullNamesWhatIsSharpBeforeAndAfter() throws {
        var marks = [mark(0, at: Vec3(0, 1.2, 4), hold: 2), mark(3, at: Vec3(0, 1.2, 4)), mark(4, at: Vec3(0, 1.2, 4))]
        marks[0].focusDistance = 4
        marks[1].focusDistance = 8
        marks[2].focusDistance = 8
        var scene = try shotScene(frames: 97, marks: marks, subject: ("person.man", [(0, .zero)]))
        scene.entities.append(PrevisEntity(
            id: "ent_table", assetID: "furniture.diningTable", name: "Table",
            placement: Placement(position: Vec3(1, 0, -4), heading: 0, scale: 1)
        ))
        let facts = try facts(scene)
        #expect(facts.focus == [
            .init(frame: 0, distance: 4, entityID: "ent_subject"),
            .init(frame: 48, distance: 4, entityID: "ent_subject"),
            .init(frame: 72, distance: 8, entityID: "ent_table"),
        ])
        #expect(facts.subjects.contains { $0.entityID == "ent_table" } && facts.props.isEmpty)
        let reopened = try JSONDecoder().decode(PromptFacts.self, from: JSONEncoder().encode(facts))
        #expect(reopened == facts)
    }

    /// Each step is too small to notice on its own. Nothing stands at these distances, so only the numbers tell.
    @Test func aFocusPullInSmallStepsKeepsItsWholeLength() throws {
        let steps = [1.00, 1.04, 1.08, 1.12]
        let marks = steps.enumerated().map { index, distance in
            var mark = mark(Double(index), at: Vec3(0, 1.6, 20))
            mark.focusDistance = distance
            return mark
        }
        let focus = try #require(try facts(shotScene(frames: 97, marks: marks)).focus)
        #expect(focus.first == .init(frame: 0, distance: 1) && focus.contains { $0.distance == 1.12 }, "\(focus)")
    }

    @Test func focusThatJumpsBetweenTwoMarksAtTheSameTimeIsInstantAndNoCut() throws {
        let place = Vec3(0, 1.6, 20)
        var marks = [mark(0, at: place), mark(2, at: place), mark(2, at: place), mark(4, at: place)]
        marks[2].id = "cam_after"
        for (index, distance) in [4.0, 4, 8, 8].enumerated() {
            marks[index].focusDistance = distance
        }
        let facts = try facts(shotScene(frames: 97, marks: marks))
        let focus = try #require(facts.focus)
        #expect(focus.map(\.distance) == [4, 4, 8], "\(focus)")
        #expect(focus.count == 3 && focus[2].frame == focus[1].frame + 1 && abs(focus[2].frame - 48) <= 1)
        #expect(facts.cameraCuts == nil && facts.cameraLegs.map(\.move) == [.static])
    }

    @Test func focusThatFollowsAWalkingSubjectIsOnePoint() throws {
        var marks = [mark(0, at: Vec3(0, 1.6, 6)), mark(4, at: Vec3(0, 1.6, 6))]
        for index in marks.indices {
            marks[index].focusDistance = 5
        }
        let scene = try shotScene(
            frames: 97, marks: marks, subject: ("person.man", [(0, .zero), (4, Vec3(0, 0, -6))]), aimed: true
        )
        let focus = try #require(try facts(scene).focus)
        #expect(focus.count == 1 && focus.first?.entityID == "ent_subject", "\(focus)")
    }

    @Test func aShotWithoutCutsOrFocusSaysNothingAboutThem() throws {
        let json = try facts(shotScene(frames: 49, marks: [mark(0, at: Vec3(0, 1.6, 5))])).modelFactsJSON()
        #expect(!json.contains("cameraCuts") && !json.contains("\"focus\""))
    }
}
