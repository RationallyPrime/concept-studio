@testable import ConceptStudio
import Foundation
import PrevisCore
import Testing

/// From words on the page to a scene and a shot that start with them.
@MainActor struct ScreenplayPlanningTests {
    private func opened(_ film: ScreenplayLinkTests.Film, _ preferences: IsolatedDefaults) throws -> StudioSession {
        let session = makeTestSession(preferences: preferences.defaults)
        session.production = try ProductionProject.open(at: film.folder)
        session.selectScreenplay()
        return session
    }

    @Test func aShotStartsWithItsWordsAndTheRestOfTheSceneIsAsItWas() async throws {
        let film = try await ScreenplayLinkTests.Film()
        defer { film.remove() }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = try opened(film, preferences)
        let script = try #require(session.screenplay.screenplay).script
        let knock = script.search("KNOCK")[1]
        let selection = knock ... script.search("not* you")[0]
        let before = try #require(session.production?.scenes.first { $0.id == film.take.sceneID })
        let edit = try film.project.edit(for: film.take.sceneID)

        session.planShot(from: selection, in: film.take.sceneID, blocking: true)
        #expect(session.errorMessage == nil)
        #expect(session.editingBlockout)
        let reopened = try ProductionProject.open(at: film.folder)
        let scene = try #require(reopened.scenes.first { $0.id == film.take.sceneID })
        #expect(Array(scene.shots.dropLast()) == before.shots)
        let shot = try #require(scene.shots.last)
        #expect(session.sceneShots?.currentShotID == shot.id)
        #expect(shot.name == "That was not you")
        #expect(shot.notes.description == "INT. LIGHTHOUSE STAIRS - NIGHT")
        #expect(shot.notes.sound == "KNOCK.")
        #expect(shot.dialogue.map(\.text) == ["That was not you."])
        #expect(shot.dialogue.allSatisfy { $0.startFrame > 0 && $0.startFrame < shot.frameCount })
        let links = try #require(try reopened.screenplay())
        #expect(links.passages(for: scene.id, shot: shot.id) == Array(selection))
        // It is planned. Only the director puts it in the cut.
        #expect(try reopened.edit(for: scene.id) == edit)
    }

    /// The script's links are saved last. When they are refused, the shot made for them must not stay behind.
    @Test func aShotIsNotMadeWhenItsLinkCantBeSaved() async throws {
        let film = try await ScreenplayLinkTests.Film()
        defer { film.remove() }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = try opened(film, preferences), sceneID = film.take.sceneID
        let script = try #require(session.screenplay.screenplay).script
        let candle = script.search("candle")[0], boots = script.search("boots")[0]

        // Another process links a passage. The window hasn't heard of it.
        let other = try ProductionProject.open(at: film.folder)
        let before = try #require(other.scenes.first { $0.id == sceneID })
        let links = try #require(try other.screenplay())
        var linked = links
        linked.change(boots ... boots, adding: [.init(sceneID: sceneID)], removing: [])
        try other.saveScreenplay(linked, replacing: links, by: .agent)

        session.planShot(from: candle ... candle, in: sceneID, blocking: false)
        #expect(session.errorMessage != nil)
        let store = try #require(session.sceneShots)
        #expect(store.currentScene == before)
        #expect(try ProductionProject.open(at: film.folder).scenes.first { $0.id == sceneID } == before)
        #expect(session.screenplay.screenplay?.record == linked.record)

        // The window caught up, so the same request now goes through.
        session.errorMessage = nil
        session.planShot(from: candle ... candle, in: sceneID, blocking: false)
        #expect(session.errorMessage == nil)
        #expect(store.currentScene?.shots.count == before.shots.count + 1)
    }

    @Test func aHeadingBecomesASceneInScriptOrderAndItsFirstShotIsNotLeftEmpty() async throws {
        let film = try await ScreenplayLinkTests.Film()
        defer { film.remove() }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = try opened(film, preferences)
        let script = try #require(session.screenplay.screenplay).script
        let headings = script.passages.indices.filter { script.passages[$0].kind == .heading }
        let first = try #require(session.production?.scenes.first?.id)
        session.editScreenplay { $0.link(headings[0], to: [.init(sceneID: first)]) }
        session.createScene(forHeading: headings[1])
        let scenes = try #require(session.production?.scenes)
        #expect(scenes.map(\.name) == ["Repeated take", "Lighthouse Stairs - Night", "Repeated take"])
        #expect(session.screenplay.screenplay?.scenes(at: headings[1] + 1) == [scenes[1].id])

        let candle = script.search("candle")[0]
        session.planShot(from: candle ... candle, in: scenes[1].id, blocking: false)
        #expect(!session.editingBlockout)
        #expect(session.sceneShots?.currentScene?.shots.map(\.name) == ["She climbs with a candle"])
        let boots = script.search("boots")[0]
        session.selectScreenplay()
        session.planShot(from: boots ... boots, in: scenes[1].id, blocking: false)
        #expect(session.sceneShots?.currentScene?.shots.count == 2)
    }

    @Test func aSceneMadeLaterStillComesBeforeTheOnesBelowIt() async throws {
        let film = try await ScreenplayLinkTests.Film()
        defer { film.remove() }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = try opened(film, preferences)
        let script = try #require(session.screenplay.screenplay).script
        let headings = script.passages.indices.filter { script.passages[$0].kind == .heading }
        for heading in headings.reversed() {
            session.createScene(forHeading: heading)
        }
        let made = try #require(session.production).scenes.map(\.name).filter { $0 != "Repeated take" }
        #expect(made == ["Lighthouse Kitchen - Night", "Lighthouse Stairs - Night", "Lighthouse Kitchen - Night"])

        // Music the director wrote on the empty first shot is theirs, so the new shot goes beside it.
        let scene = try #require(session.screenplay.screenplay?.scenes(at: headings[1]).first)
        session.openScene(scene)
        let first = try #require(session.sceneShots?.currentShot)
        session.sceneShots?.run(.setNotes(first.id, ShotNotes(description: "", sound: "", music: "A low organ")))
        session.selectScreenplay()
        let candle = script.search("candle")[0]
        session.planShot(from: candle ... candle, in: scene, blocking: false)
        #expect(session.sceneShots?.currentScene?.shots.map(\.notes.music) == ["A low organ", ""])
    }

    @Test func aSpeechGetsRoomForEveryLine() throws {
        let words = Array(repeating: "I have counted every step of this stair and it is one short.", count: 4)
        let text = "INT. STAIRS - NIGHT\n\n" + words.map { "BRYNJA\n(flat)\n\($0)" }.joined(separator: "\n\n")
        let script = Screenplay(text: text, revision: "test")
        let draft = try #require(ScreenplayShotDraft(script, 0 ... script.passages.count - 1))
        #expect(draft.speech.map(\.startFrame) == draft.speech.map(\.startFrame).sorted())
        #expect(Set(draft.speech.map(\.startFrame)).count == 4)
        #expect(try #require(draft.frames) > draft.speech[3].startFrame)
        // A heading alone is a place, not a shot.
        #expect(ScreenplayShotDraft(script, 0 ... 0) == nil)
    }
}
