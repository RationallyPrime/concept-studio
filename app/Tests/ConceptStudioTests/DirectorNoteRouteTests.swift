import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

/// Which way of doing it each part of a note gets. A wrong one costs a render, so an answer that doesn't hold
/// together is refused before anyone can confirm it.
extension DirectorNoteTests {
    /// A 10-second H3 take at 1 MP that plays frames 24–215.
    private func form(
        _ note: String, model: ShotRenderModel = .h3, routes: [DirectorNote.Route] = DirectorNote.Route.allCases,
        crop: SceneCrop? = nil
    ) -> DirectorNote.Form {
        DirectorNote.Form(
            note: note, routes: routes, frameCount: 240, plays: 24 ..< 216, crop: crop, model: model,
            labels: ["<Subject 1>"]
        )
    }

    private func problems(_ answers: [JSONValue], in form: DirectorNote.Form) throws -> [String] {
        try form.problems(JSONDecoder().decode(DirectorNote.Proposal.self, from: Data(Self.reply(answers).utf8)))
    }

    @Test func aNoteWithTwoProblemsGetsOneAnswerForEach() throws {
        let note = "Her left hand melts at the end, and it takes too long before she turns."
        let hand = Self.answer(["Her left hand melts at the end"], .region, "A relaxed left hand.")
        let slow = Self.answer(["it takes too long before she turns"], .trim, "Start later.", frames: 60 ... 215)
        #expect(try problems([hand, slow], in: form(note)).isEmpty)
        // One action may answer both, but one problem never gets two.
        let both = Self.answer(
            ["Her left hand melts at the end", "it takes too long before she turns"], .newTake, "<Subject 1> turns."
        )
        #expect(try problems([both], in: form(note)).isEmpty)
        let again = Self.answer(["hand melts"], .span, "The whole picture again.")
        #expect(try problems([hand, again], in: form(note)).contains { $0.contains("answered twice") })
        let new = Self.answer(["it takes too long before she turns"], .newTake, "<Subject 1> turns at once.")
        #expect(try problems([hand, new], in: form(note)).contains { $0.contains("one or the other") })
        let cut = Self.answer(["Her left hand melts at the end"], .trim, "End earlier.", frames: 24 ... 190)
        #expect(try problems([cut, slow], in: form(note)).contains { $0.contains("Use trim once") })
        // The app can't make a model see the second problem, but it says that nothing was proposed for it.
        let proposal = DirectorNote.Proposal(answers: [.init(words: ["Her hand melts"], route: .region, change: "")])
        #expect(proposal
            .unanswered(in: "Her hand melts. And she’s too slow to turn!") == ["And she’s too slow to turn!"])
    }

    @Test func aQuoteHasToBeInTheNote() throws {
        let note = "Don’t cut so early.  The hand, the hand holding the cup shakes."
        let line = Self.answer(["don't cut so early"], .trim, "End later.", frames: 24 ... 239)
        let hands = [
            Self.answer(["The hand"], .region, "A still hand."),
            Self.answer(["the hand holding the cup"], .reframe, "The hand holds the cup still."),
        ]
        #expect(try problems([line] + hands, in: form(note)).isEmpty)
        let invented = Self.answer(["her coat is wrong"], .region, "A red coat.")
        #expect(try problems([line, invented], in: form(note)).contains { $0.contains("not in the note") })
        #expect(try problems([Self.answer([], .pause, "Wait.")], in: form(note)).contains { $0.contains("Quote") })
        #expect(try !problems([], in: form(note)).isEmpty)
    }

    @Test func aRouteThisTakeCannotHaveOrThatChangesNothingIsRefused() throws {
        func refused(
            _ route: DirectorNote.Route, _ change: String = "x", box: [Int] = [], frames: ClosedRange<Int>? = nil,
            in form: DirectorNote.Form
        ) throws -> Bool {
            try !problems([Self.answer(["Fix this"], route, change, box: box, frames: frames)], in: form).isEmpty
        }
        let h3 = form("Fix this", crop: SceneCrop(x: 0.1, y: 0, width: 0.8, height: 0.8))
        #expect(try refused(.trim, in: h3))
        #expect(try refused(.trim, frames: 24 ... 240, in: h3))
        #expect(try refused(.trim, frames: 24 ... 215, in: h3))
        #expect(try !refused(.trim, frames: 24 ... 200, in: h3))
        #expect(try refused(.crop, in: h3))
        #expect(try refused(.crop, box: [0, 0, 1000, 1000], in: h3))
        #expect(try refused(.crop, box: [100, 0, 900, 800], in: h3))
        #expect(try !refused(.crop, box: [200, 100, 800, 700], in: h3))
        #expect(try refused(.newTake, "<Subject 2> enters.", in: h3))
        #expect(try !refused(.newTake, "<Subject 1> enters.", in: h3))
        #expect(try refused(.none, " ", in: h3))
        // A box the model can't place is drawn by the person.
        #expect(try !refused(.region, "A relaxed hand.", in: h3))
        let ltx = form("Fix this", model: .ltx25, routes: [.trim, .pause, .crop, .performance, .newTake, .none])
        #expect(try refused(.region, "A relaxed hand.", in: ltx))
        #expect(try refused(.newTake, "<Subject 1> enters.", in: ltx))
        #expect(try !refused(.newTake, "A woman enters.", in: ltx))
    }

    @Test func aWrongAnswerIsSentBackOnceAndThenNothingIsProposed() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root)
        let note = try await f.note(), words = "Make it rain and fix her hand."
        let rain = Self.answer(["Make it rain"], .newTake, "She waits in the rain.")
        let hand = Self.answer(["fix her hand"], .region, "A relaxed hand.")
        let both = Self.answer(["Make it rain", "fix her hand"], .newTake, "She waits in the rain, hands still.")
        let lab = StandInLab { text in
            Self.reply(text.contains("Choose one or the other") ? [both] : [rain, hand])
        }
        let answers = try await ask(words, about: note, in: f, lab: lab).answers
        #expect(answers.map(\.route) == [.newTake] && answers.first?.words.count == 2)
        #expect(await lab.requests.count == 2)

        let stubborn = StandInLab { _ in Self.reply([rain, hand]) }
        await #expect(throws: (any Error).self) {
            try await ask(words, about: note, in: f, lab: stubborn)
        }
        #expect(await stubborn.requests.count == 2)
        #expect(try f.project.edit(for: f.scene.id) == f.edit)
    }

    /// The picture is 32 pixels high, so no mouth in it is big enough to redraw.
    @Test func onlyRoutesTheTakeCanHaveAreOffered() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root)
        let note = try await f.note()
        let lab = StandInLab { _ in Self.reply([Self.answer(["Say it again"], .performance, "No.")]) }
        await #expect(throws: (any Error).self) { try await ask("Say it again", about: note, in: f, lab: lab) }
        #expect(await lab.asked.first?.words.contains("Perform recorded line: Draw at least 32") == true)

        var take = note.current.take
        take.request.renderModel = .ltx25
        #expect(TakeRepair.Operation.allCases.filter { TakeRepair.issue($0, of: take, frames: 0 ..< 1) == nil } == [])
        #expect(TakeRepair.modelIssue(.performance, .ltx25) == nil)
    }

    /// A trim and a framing from one note, saved one after the other and taken back in turn.
    @Test func freeChangesAreSavedOneAtATimeAndComeOffInTurn() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root)
        let crop = SceneCrop(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        let trim = DirectorCutChange.Kind.trim(4 ... 6), frame = DirectorCutChange.Kind.crop(crop)
        let desk = DirectorCutDesk(
            project: f.project, scene: f.scene, placementID: f.edit.placements[1].placementID, edit: f.edit, cut: f.cut
        )
        try await desk.offer([trim, frame])
        #expect(desk.shown == trim && desk.clock.reels.map(\.timing.endFrameExclusive) == [6, 6])
        #expect(try f.project.edit(for: f.scene.id) == f.edit)
        try await desk.apply(trim)
        try await desk.apply(frame)
        let saved = try f.project.edit(for: f.scene.id).placements[1]
        #expect(saved.inFrame == 4 && saved.outFrameExclusive == 7 && saved.crop == crop)
        #expect(desk.plays == 4 ..< 7 && !desk.canUndo(trim))
        try await desk.undo(trim)
        #expect(try f.project.edit(for: f.scene.id).placements[1] == saved)
        try await desk.undo(frame)
        try await desk.undo(trim)
        #expect(try f.project.edit(for: f.scene.id) == f.edit)
        // What the cut already does, and frames the take doesn't have.
        try await desk.offer([.trim(6 ... 8), .trim(0 ... 9)])
        #expect(desk.change(.trim(6 ... 8)) == nil && desk.change(.trim(0 ... 9)) == nil)
    }

    @Test func aNewTakeSavesItsTextOnlyOverTheTextItWasDraftedFrom() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root)
        let shot = f.scene.shots[1].id, part = FilmPart.shotText(f.scene.id, shot)
        try f.project.savePlan(ShotPlan(writtenShot: "He answers."), sceneID: f.scene.id, shotID: shot)
        let session = StudioSession.withLab(film: f.project)
        let lab = StandInLab { text in
            #expect(text.contains("The shot’s text\nHe answers."))
            return Self.reply([Self.answer(["Make it rain"], .newTake, "He answers in the rain.")])
        }
        let controls = ShotControls(content: sheet(for: f, in: session, lab: lab))
        defer { controls.close() }
        try await controls.write("Make it rain", in: "Director’s instructions")
        try await controls.press("Propose changes")
        try await controls.requireText("He answers in the rain.")
        #expect(try f.project.read(part).text == "He answers.")
        // Somebody writes the shot in the meantime, and then puts it back.
        let first = try f.project.read(part)
        let other = try f.project.change(
            part, to: "He leaves.", basedOn: first.version, by: .person, named: "Edit text"
        )
        try await controls.press("Save this text and open the shot…")
        #expect(try f.project.read(part).text == "He leaves.")
        try f.project.change(part, to: "He answers.", basedOn: other.version, by: .person, named: "Edit text")
        try await controls.press("Save this text and open the shot…")
        #expect(await eventually { (try? f.project.read(part).text) == "He answers in the rain." })
        #expect(session.workspace == .sceneShots(f.project.id, f.scene.id))
        #expect(session.filmUndo?.undoName == "Change shot text from note")
        #expect(session.compute.jobs.records.isEmpty)
        #expect(try f.project.takes(sceneID: f.scene.id, shotID: shot).count == 1)
    }
}
