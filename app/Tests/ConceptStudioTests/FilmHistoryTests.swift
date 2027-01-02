import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

/// Safe saving and the one Undo of a film. Each test reads the film from disk again, as a fresh launch would.
@MainActor @Suite("A film's Undo")
struct FilmHistoryTests {
    @MainActor
    private struct Film {
        let root = temporaryTestDirectory("film-history")
        let project: ProductionProject
        let scene: PrevisScene

        init() throws {
            var project = try ProductionProject.create(at: root, name: "Lantern")
            try project.storeAsset(project.newAsset(name: "Ava", role: .character))
            scene = try project.createScene(named: "Kitchen")
            self.project = project
            try? FileManager.default.removeItem(at: steps)
        }

        var shot: Shot {
            scene.shots[0]
        }

        var history: FilmHistory {
            FilmHistory(film: root)
        }

        var steps: URL {
            root.appendingPathComponent(".conceptstudio/undo")
        }

        var stepFiles: [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: steps.path)) ?? []).sorted()
        }

        var text: String {
            get throws { try reopened.read(.shotText(scene.id, shot.id)).text }
        }

        var reopened: ProductionProject {
            get throws { try ProductionProject.open(at: root) }
        }

        /// What the shot page does on each keystroke.
        func type(_ words: String, over base: ShotPlan? = nil) throws {
            let base = try base ?? reopened.plan(sceneID: scene.id, shot: shot)
            var plan = base
            plan.writtenShot = words
            try project.savePlan(plan, replacing: base, for: shot, in: scene)
        }

        /// What an agent does: it reads, and names the version it read.
        @discardableResult
        func agent(_ words: String, basedOn version: String? = nil) throws -> FilmPart.Text {
            let part = FilmPart.shotText(scene.id, shot.id), other = try reopened
            return try other.change(
                part, to: words, basedOn: version ?? other.read(part).version, by: .agent, named: "Rewrite shot"
            )
        }

        func louder(_ target: LoudnessTarget?) throws {
            let edit = try project.edit(for: scene.id)
            var updated = edit
            updated.loudness = target
            try project.saveEdit(updated, replacing: edit, for: scene.id, as: "Change loudness")
        }

        func remove() {
            try? FileManager.default.removeItem(at: root)
        }
    }

    // MARK: Two writers

    @Test func theLaterOfTwoSavesIsRefusedWithTheCurrentTextAndUndoTakesBothBackInOrder() throws {
        let film = try Film()
        defer { film.remove() }
        let onScreen = try film.reopened.plan(sceneID: film.scene.id, shot: film.shot)
        try film.type("Ava opens the door.")
        let read = try film.reopened.read(.shotText(film.scene.id, film.shot.id))
        try film.agent("Ava opens the red door.", basedOn: read.version)

        let late = #expect(throws: FilmConflict.self) { try film.agent("Ava waits.", basedOn: read.version) }
        #expect(late?.current.text == "Ava opens the red door.")
        #expect(late?.localizedDescription.contains("Ava opens the red door.") == true)
        // The refusal has all it takes to try again.
        let version = try #require(late?.current.version)
        #expect(try version == (film.reopened.read(.shotText(film.scene.id, film.shot.id)).version))

        // The window still shows its own first words. What is typed over them is refused, and both texts are kept.
        var shown = onScreen
        shown.writtenShot = "Ava opens the door."
        let refused = #expect(throws: FilmConflict.self) { try film.type("Ava opens the door slowly.", over: shown) }
        #expect(refused?.pending?.mine == "Ava opens the door slowly.")
        #expect(refused?.pending?.saved == "Ava opens the red door.")
        #expect(try film.text == "Ava opens the red door.")
        try film.reopened.keepMine(#require(refused))
        #expect(try film.text == "Ava opens the door slowly.")

        let session = makeTestSession()
        session.production = try film.reopened
        let undo = try #require(session.filmUndo)
        undo.undo()
        #expect(undo.undoName == "Rewrite shot" && undo.next.undo?.author == .agent)
        undo.undo()
        #expect(try film.text == "Ava opens the door.")
        #expect(undo.notice?.text.contains("Kitchen, \(film.shot.name)") == true)
        undo.undo()
        #expect(try film.text.isEmpty && !undo.canUndo)
        for words in ["Ava opens the door.", "Ava opens the red door."] {
            undo.redo()
            #expect(try film.text == words)
        }
    }

    @Test func twoWritersChangingDifferentThingsInOneShotBothKeepTheirs() throws {
        let film = try Film()
        defer { film.remove() }
        let shown = try film.reopened.plan(sceneID: film.scene.id, shot: film.shot)
        try film.agent("Ava opens the door.")
        var mine = shown
        mine.fixedSeed = 7
        let merged = try film.project.savePlan(mine, replacing: shown, for: film.shot, in: film.scene)
        #expect(merged.writtenShot == "Ava opens the door." && merged.fixedSeed == 7)
        let saved = try film.reopened.plan(sceneID: film.scene.id, shot: film.shot)
        #expect(saved == merged)
    }

    @Test func blockoutAndDescriptionsAreNeverWrittenOverSomethingNewer() throws {
        let film = try Film()
        defer { film.remove() }
        let window = try film.project.sceneStore(for: film.scene), other = try film.project.sceneStore(for: film.scene)
        var refused: [any Error] = []
        window.onError = { refused.append($0) }
        try other.perform(.renameShot(film.shot.id, name: "Doorway"))
        #expect(throws: FilmConflict.self) { try window.perform(.renameShot(film.shot.id, name: "Window")) }
        #expect(window.currentShot?.name == "Doorway")
        try window.perform(.renameShot(film.shot.id, name: "Window"))
        #expect(try film.reopened.scenes[0].shots[0].name == "Window")

        // The description was typed while another copy of Studio saved one.
        var project = try film.reopened
        let id = project.assets[0].id, part = FilmPart.description(id)
        try project.change(part, to: "Red coat", basedOn: project.read(part).version, by: .agent, named: "Describe")
        project = try film.reopened
        let conflict = #expect(throws: FilmConflict.self) {
            try project.saveDescription("Blue coat", replacing: "", of: id)
        }
        #expect(conflict?.pending?.mine == "Blue coat" && conflict?.pending?.saved == "Red coat")
    }

    /// The other writer is another process, so a lock inside this one would prove nothing.
    @Test func aSaveWaitsForAnotherProcessThatIsSaving() throws {
        let film = try Film()
        defer { film.remove() }
        let holder = Process(), ready = Pipe()
        holder.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        holder.arguments = ["-e", """
        use Fcntl ":flock"; $| = 1; open(F, "<", $ARGV[0]) or die; flock(F, LOCK_EX) or die;
        print "held"; select(undef, undef, undef, 0.4); open(G, ">", "$ARGV[0]/released"); close(G);
        """, film.root.path]
        holder.standardOutput = ready
        try holder.run()
        defer { holder.waitUntilExit() }
        #expect(ready.fileHandleForReading.readData(ofLength: 4) == Data("held".utf8))
        #expect(throws: FolderLock.Busy.self) { try FolderLock.hold(film.root, patience: 0.05) {} }
        try film.type("After the other one.")
        #expect(FileManager.default.fileExists(atPath: film.root.appendingPathComponent("released").path))
        #expect(try film.text == "After the other one.")
    }

    // MARK: Steps

    @Test func typingIsOneStepUntilSomethingElseHappens() throws {
        let film = try Film()
        defer { film.remove() }
        for words in ["A", "Av", "Ava"] {
            try film.type(words)
        }
        try film.louder(.minus16)
        try film.type("Ava waits.")
        for expected in ["Ava", "Ava", ""] {
            _ = try film.history.undo()
            #expect(try film.text == expected)
        }
        #expect(try film.project.edit(for: film.scene.id).loudness == nil)
    }

    /// The fingers of a person and an agent in the same field are never one step.
    @Test func anAgentsChangeIsNeverJoinedToAPersonsTyping() throws {
        let film = try Film()
        defer { film.remove() }
        try film.type("Ava")
        try film.agent("Ava waits")
        try film.type("Ava waits.")
        _ = try film.history.undo()
        #expect(try film.text == "Ava waits")
        _ = try film.history.undo()
        #expect(try film.text == "Ava")
    }

    @Test func aStepThatNoLongerFitsIsDroppedAndTheOnesUnderItStillWork() throws {
        let film = try Film()
        defer { film.remove() }
        try film.louder(.minus16)
        try film.type("Ava opens the door.")
        // Saved without a step, as a version of Studio from before this history would.
        var plan = try film.reopened.plan(sceneID: film.scene.id, shot: film.shot)
        plan.writtenShot = "Written elsewhere."
        try film.project.savePlan(plan, sceneID: film.scene.id, shotID: film.shot.id)

        let session = makeTestSession()
        session.production = try film.reopened
        let undo = try #require(session.filmUndo)
        undo.undo()
        #expect(try film.text == "Written elsewhere.")
        #expect(undo.notice?.text.contains("can’t be undone") == true && undo.undoName == "Change loudness")
        undo.undo()
        #expect(try film.project.edit(for: film.scene.id).loudness == nil && film.text == "Written elsewhere.")
    }

    /// Undo takes back decisions. What was made or paid for stays.
    @Test func undoLeavesPicturesRecordingsAndTakesInTheFilm() async throws {
        let film = try Film()
        defer { film.remove() }
        let take = try await ProductionMovieFixture.deliver(
            in: film.project, sceneID: film.scene.id, shotID: film.shot.id, frames: 9
        )
        try await film.project.commitChoice(
            film.project.prepareChoice(sceneID: film.scene.id, shotID: film.shot.id, takeID: take.id)
        )
        var project = try film.reopened
        let id = project.assets[0].id, picture = film.root.appendingPathComponent("ava.png")
        try Data("picture".utf8).write(to: picture)
        try project.addPictures([picture], cuts: [:], originals: [picture], to: id)
        let kept = try project.assets[0].pictures[0].source(in: film.root, useCut: false)
        try project.removePicture(project.assets[0].pictures[0].id, from: id)

        _ = try film.history.undo()
        #expect(try film.reopened.assets[0].pictures.count == 1)
        while case .moved = try film.history.undo() {}
        #expect(FileManager.default.fileExists(atPath: kept.path))
        #expect(try film.reopened.takes(sceneID: film.scene.id, shotID: film.shot.id).map(\.id) == [take.id])
        #expect(try film.project.edit(for: film.scene.id).chosenTakeByShot.isEmpty)
    }

    // MARK: Interrupted, damaged, full and old

    /// A change to a shot's canvas and plan is two files. Each case is what a crash at a different moment leaves.
    @Test(arguments: ["nothing written", "one file written", "all written", "undo half done"])
    func anInterruptedSaveIsFinishedWhenTheFilmOpens(moment: String) throws {
        let film = try Film()
        defer { film.remove() }
        let files = FileManager.default
        let store = try film.project.sceneStore(for: film.scene)
        let plan = try film.project.plan(sceneID: film.scene.id, shot: film.shot)
        let blockout = film.project.shotsURL(for: film.scene.id)
        let planFile = film.root.appendingPathComponent("scenes/\(film.scene.id)/shots/\(film.shot.id)/plan.json")
        let oldBlockout = try Data(contentsOf: blockout)
        var wide = plan
        try wide.setFrame(for: film.shot, aspect: .cinema, in: store) { updated in
            try film.project.savePlan(updated, replacing: plan, for: film.shot, in: film.scene)
        }
        let done = try #require(film.stepFiles.last)
        let undoing = moment == "undo half done"
        try files.moveItem(
            at: film.steps.appendingPathComponent(done),
            to: film.steps.appendingPathComponent(done.replacing("done", with: undoing ? "undoing" : "writing"))
        )
        if moment == "nothing written" { try files.removeItem(at: planFile) }
        if moment != "all written" { try oldBlockout.write(to: blockout) }

        let project = try film.reopened, shot = project.scenes[0].shots[0]
        let saved = try ShotFrame(shot: shot, plan: project.plan(sceneID: film.scene.id, shot: shot))
        #expect((saved.aspect == .cinema) == !undoing)
        #expect(files.fileExists(atPath: planFile.path) == !undoing)
        _ = try undoing ? film.history.redo() : film.history.undo()
        #expect(try (film.reopened.scenes[0].shots[0].canvas == film.shot.canvas) == !undoing)
    }

    @Test func aDamagedHistoryNeverStopsAFilmFromOpeningOrSaving() throws {
        let film = try Film()
        defer { film.remove() }
        try film.type("Ava opens the door.")
        let outside = temporaryTestDirectory("outside")
        try Data("keep".utf8).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        // Cut short, unknown, and one that names a file the film doesn't own.
        try Data("{".utf8).write(to: film.steps.appendingPathComponent("00000007.writing.json"))
        try Data(#"{"version":99}"#.utf8).write(to: film.steps.appendingPathComponent("00000008.done.json"))
        let real = try String(contentsOf: film.steps.appendingPathComponent("00000001.done.json"), encoding: .utf8)
        let escaping = real.replacing(
            /"path":"[^"]*plan\.json"/, with: "\"path\":\"../\(outside.lastPathComponent)\""
        )
        #expect(escaping != real)
        try Data(escaping.utf8).write(to: film.steps.appendingPathComponent("00000009.done.json"))

        try film.louder(.minus16)
        _ = try film.history.undo()
        #expect(try film.project.edit(for: film.scene.id).loudness == nil)
        _ = try film.history.undo()
        #expect(try film.text.isEmpty)
        #expect(try Data(contentsOf: outside) == Data("keep".utf8))

        // A file where the folder belongs: no history can be kept, and the film still saves.
        try FileManager.default.removeItem(at: film.steps)
        try Data().write(to: film.steps)
        try film.type("Ava waits.")
        #expect(try film.text == "Ava waits." && film.history.latest().undo == nil)
    }

    @Test func theHistoryKeepsTheNewestStepsAndLetsTheOldestGo() throws {
        let film = try Film()
        defer { film.remove() }
        for index in 0 ... FilmHistory.maximumSteps {
            try film.louder(index.isMultiple(of: 2) ? .minus16 : nil)
        }
        #expect(film.stepFiles.count == FilmHistory.maximumSteps)
        #expect(film.stepFiles.first?.hasPrefix("00000002") == true)
    }

    /// Saved by 1.3, which kept frames and an open assignment in the plan and had no history.
    @Test func aFilmSavedBy13OpensAndLosesNothing() throws {
        let film = try Film()
        defer { film.remove() }
        let folder = film.root.appendingPathComponent("scenes/\(film.scene.id)/shots/\(film.shot.id)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("""
        {"version":5,"writtenShot":"Ava opens the door.","branches":["nag","manualPrompts"],"fixedSeed":12,
        "frameHistory":[{"canvas":{"width":544,"height":960},"aspect":"9:16","megapixels":0.5}],
        "controls":{"35.style":"Shot on film.","49.preset.steps":30},
        "routes":[{"slug":"ava","method":"adapter","strength":0.7,"runID":"r1","checkpoint":"ava.safetensors"}]}
        """.utf8).write(to: folder.appendingPathComponent("plan.json"))
        #expect(film.stepFiles.isEmpty)

        let plan = try film.reopened.plan(sceneID: film.scene.id, shot: film.shot)
        #expect(plan.fixedSeed == 12 && plan.routes.first?.strength == 0.7 && plan.controls.count == 2)
        try film.type("Ava waits.")
        var changed = plan
        changed.writtenShot = "Ava waits."
        #expect(try film.reopened.plan(sceneID: film.scene.id, shot: film.shot) == changed)
        _ = try film.history.undo()
        #expect(try film.reopened.plan(sceneID: film.scene.id, shot: film.shot) == plan)
    }
}
