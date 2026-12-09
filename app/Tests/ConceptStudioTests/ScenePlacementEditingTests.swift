@testable import ConceptStudio
import Foundation
import Testing

@Suite("Scene placement editing")
struct ScenePlacementEditingTests {
    @Test func reorderAndRepeatKeepIndependentTrimsAndStableIDs() throws {
        var edit = SceneEdit()
        let first = edit.append(shotID: "first")
        let second = edit.append(shotID: "second")
        edit.chosenTakeByShot = ["first": "A", "second": "B"]
        try edit.trim(first, first: 1, last: 7, frameCount: 9)
        edit.move(second, to: 0)
        let repeated = edit.repeatPlacement(first)
        let copy = try #require(repeated)
        #expect(edit.placements.map(\.placementID) == [second, first, copy])
        #expect(copy != first)
        #expect(edit.placements.map(\.shotID) == ["second", "first", "first"])
        #expect(edit.placements.map(\.inFrame) == [nil, 1, 1])
        #expect(edit.placements.map(\.outFrameExclusive) == [nil, 8, 8])
        try edit.trim(copy, first: 0, last: 8, frameCount: 9)
        #expect(edit.placements.map(\.inFrame) == [nil, 1, nil])
        #expect(edit.placements.map(\.outFrameExclusive) == [nil, 8, nil])
        #expect(edit.chosenTakeByShot == ["first": "A", "second": "B"])
    }

    @Test func sceneFinishAppliesToCurrentAndFuturePlacementsWhileRepeatsKeepTheirOverride() throws {
        var edit = SceneEdit()
        let first = edit.append(shotID: "first")
        edit.sceneFinish = .interpolate
        edit.loudness = .minus16
        edit.placements[0].finishSettings = .upscale
        let persisted = try JSONDecoder().decode(SceneEdit.self, from: JSONEncoder().encode(edit))
        edit = persisted
        #expect(edit.loudness == .minus16)
        _ = edit.repeatPlacement(first)
        edit.append(shotID: "second")
        #expect(edit.placements.map { $0.finish(using: edit.sceneFinish) } == [.upscale, .upscale, .interpolate])
        edit.placements[1].finishOverride = .source
        edit.sceneFinish = .upscale
        #expect(edit.placements.map { $0.finish(using: edit.sceneFinish) } == [.upscale, nil, .upscale])
        edit.placements[1].finishOverride = .inherit
        #expect(edit.placements[1].finish(using: edit.sceneFinish) == .upscale)
    }

    @Test func singleFrameAndInvalidEditsKeepTheirBoundaries() throws {
        var edit = SceneEdit()
        let id = edit.append(shotID: "one")
        try edit.trim(id, first: 5, last: 5, frameCount: 9)
        #expect(edit.placements.first?.inFrame == 5)
        #expect(edit.placements.first?.outFrameExclusive == 6)
        let saved = edit
        for (first, last) in [(-1, 3), (4, 3), (0, 9), (0, Int.max)] {
            #expect(throws: StudioError.self) { try edit.trim(id, first: first, last: last, frameCount: 9) }
        }
        edit.move(id, to: -1)
        edit.move(id, to: 1)
        let unknown = edit.repeatPlacement(UUID())
        #expect(unknown == nil)
        #expect(edit == saved)
    }
}
