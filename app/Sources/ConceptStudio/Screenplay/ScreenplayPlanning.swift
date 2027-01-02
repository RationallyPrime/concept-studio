import Foundation
import PrevisCore
import ShotsMedia
import SwiftUI

/// What a passage gives a new shot to start from. The words go where Blockout and the storyboard already look for
/// them, and the prompt stays the director's to write.
struct ScreenplayShotDraft: Equatable {
    struct Speech: Equatable {
        let speaker: String?
        let text: String
        let startFrame: Int
    }

    let name: String
    let notes: ShotNotes
    let speech: [Speech]
    /// Long enough for every line at a reading pace. Nil when nothing is said.
    let frames: Int?

    /// Nil when the selection has no action, sound or speech in it.
    init?(_ script: Screenplay, _ selection: ClosedRange<Int>) {
        let passages = script.passages[selection]
        let seen = passages.filter { [.action, .centered].contains($0.kind) }.map { Self.plain($0.text) }
        let heard = passages.filter { $0.kind == .sound }.map { Self.plain($0.text) }
        let manner = passages.filter { $0.kind == .parenthetical }.map { "\($0.speaker ?? "") \($0.text)" }
        let said = passages.filter { $0.kind == .dialogue || $0.kind == .lyric }
        guard let title = seen.first ?? said.first.map({ Self.plain($0.text) }) ?? heard.first else { return nil }
        name = Self.title(title)
        let place = script.heading(of: selection.lowerBound).map { [$0.text] } ?? []
        notes = ShotNotes(
            description: (place + seen + manner).joined(separator: "\n"), sound: heard.joined(separator: "\n"),
            music: ""
        )
        // Half a second before the first line and after each, so none of them starts on the cut.
        var clock = 0.5
        speech = said.map { passage in
            let line = SceneSubtitles.Line(Self.plain(passage.text), start: clock)
            defer { clock += line.duration + 0.5 }
            return Speech(
                speaker: passage.speaker, text: line.text, startFrame: Int((clock * Double(FrameGrid.fps)).rounded())
            )
        }
        frames = said.isEmpty ? nil : Int((clock * Double(FrameGrid.fps)).rounded(.up))
    }

    private static func plain(_ text: String) -> String {
        String(ScreenplayText.styled(text).characters)
    }

    private static func title(_ text: String) -> String {
        let words = text.split(whereSeparator: \.isWhitespace).prefix(5).joined(separator: " ")
        return words.trimmingCharacters(in: .punctuationCharacters)
    }

    /// `INT. LIGHTHOUSE KITCHEN - NIGHT` becomes `Lighthouse Kitchen - Night`.
    static func sceneName(_ heading: String) -> String {
        let place = heading.replacing(/^(INT\.?\/EXT|EXT\.?\/INT|INT|EXT|EST|I\/E)[. ]+/.ignoresCase(), with: "")
        return (place.isEmpty ? heading : place).capitalized
    }
}

extension StudioSession {
    /// Makes a scene for a heading, after the scene of the nearest heading above it, and links the two.
    func createScene(forHeading index: Int) {
        guard flushShots(), var project = production, let screenplay = screenplay.screenplay else { return }
        do {
            let scene = try project.createScene(
                named: ScreenplayShotDraft.sceneName(screenplay.script.passages[index].text)
            )
            if let next = sceneToPrecede(index, in: screenplay, of: project, new: scene.id) {
                try project.moveScene(scene.id, before: next)
            }
            production = project
            editScreenplay { $0.link(index, to: $0.targets(at: index) + [.init(sceneID: scene.id)]) }
        } catch { show(error) }
    }

    /// The scene that comes right after the nearest linked heading above, or belongs to the nearest one below. Nil
    /// leaves the new scene where it is, at the end.
    private func sceneToPrecede(
        _ heading: Int, in screenplay: ProductionScreenplay, of project: ProductionProject, new: SceneID
    ) -> SceneID? {
        let script = screenplay.script
        func places(_ index: Int) -> [Int] {
            guard script.passages[index].kind == .heading else { return [] }
            let linked = Set(screenplay.scenes(at: index))
            return project.scenes.indices.filter { linked.contains(project.scenes[$0].id) }
        }
        let next: Int
        if let above = script.passages.indices[..<heading].reversed().lazy.compactMap({ places($0).last }).first {
            next = above + 1
        } else if let below = script.passages.indices[(heading + 1)...].lazy.compactMap({ places($0).first }).first {
            next = below
        } else { return nil }
        return project.scenes[next].id == new ? nil : project.scenes[next].id
    }

    /// Adds a shot that starts from these words, links them to it and opens it.
    func planShot(from selection: ClosedRange<Int>, in sceneID: SceneID, blocking: Bool) {
        guard let project = production, let screenplay = screenplay.screenplay,
              let draft = ScreenplayShotDraft(screenplay.script, selection) else { return }
        openScene(sceneID)
        guard let store = sceneShots, store.currentSceneID == sceneID, let scene = store.currentScene else { return }
        do {
            let shot: ShotID
            var setup: [ShotsCommand] = []
            if let first = scene.shots.first, scene.shots.count == 1, isUntouched(first, in: scene, screenplay) {
                shot = first.id
            } else {
                shot = store.newID("shot")
                setup = [
                    .addShot(sceneID, id: shot, name: draft.name, cameraMarkID: store.newID("camera")),
                    .setCanvas(shot, project.defaultShape.startingCanvas),
                    .setRenderModel(shot, project.defaultRenderModel),
                    .setShotReferenceAssets(shot, project.sceneCast(sceneID).map(\.slug)),
                ]
            }
            // One step, so one Undo takes the whole shot away again.
            let model = project.defaultRenderModel
            try store.together(named: "Add shot from script", shot: shot) {
                try store.perform(setup + commands(for: draft, shot: shot, in: scene, model: model))
                let target = ScreenplayLinks.Target(sceneID: sceneID, shotID: shot)
                try saveScreenplay { $0.change(selection, adding: [target], removing: []) }
            }
            self.screenplay.reload(production)
            openScene(sceneID, shotID: shot)
            editingBlockout = blocking
        } catch {
            show(error)
            self.screenplay.reload(production)
        }
    }

    private func commands(
        for draft: ScreenplayShotDraft, shot: ShotID, in scene: PrevisScene, model: ShotRenderModel
    ) -> [ShotsCommand] {
        var commands: [ShotsCommand] = [.renameShot(shot, name: draft.name), .setNotes(shot, draft.notes)]
        if let frames = draft.frames {
            let longest = Int(model.maximumShotSeconds * Double(FrameGrid.fps))
            commands.append(.setFrameCount(shot, model.snap(min(max(frames, 124), longest))))
        }
        if !draft.speech.isEmpty {
            commands.append(.setDialogue(shot, draft.speech.map { line in
                DialogueLine(
                    id: UUID().uuidString, speakerID: line.speaker.flatMap { performer($0, in: scene) },
                    startFrame: line.startFrame, text: line.text
                )
            }))
        }
        return commands
    }

    /// The figure on the stage that wears the character the director named for this speaker.
    private func performer(_ speaker: String, in scene: PrevisScene) -> EntityID? {
        guard let project = production, let id = screenplay.screenplay?.record.speakers[speaker],
              let character = project.characterAssets.first(where: { $0.id == id }),
              let slugs = project.entry(of: character)?.appearances.map(\.slug) else { return nil }
        return scene.entities.first { $0.referenceAssetSlug.map(slugs.contains) == true }?.id
    }

    /// A new scene comes with one empty shot. The first planned shot takes its place.
    private func isUntouched(_ shot: Shot, in scene: PrevisScene, _ screenplay: ProductionScreenplay) -> Bool {
        guard shot.name == "1A", scene.entities.isEmpty, shot.prompt == nil, shot.dialogue.isEmpty,
              shot.notes == ShotNotes(description: "", sound: "", music: ""), shot.plateID == nil,
              screenplay.passages(for: scene.id, shot: shot.id).isEmpty, let project = production,
              let plan = try? project.plan(sceneID: scene.id, shot: shot, scene: scene),
              let edit = try? project.edit(for: scene.id) else { return false }
        let takes = try? project.readableTakes(sceneID: scene.id, shotID: shot.id).takes
        return takes?.isEmpty == true && !plan.hasShotText(for: shot)
            && !edit.placements.contains { $0.shotID == shot.id }
    }
}

/// Under the selected words: a new shot from them, or a scene for their heading when it has none.
struct ScreenplayPlanSection: View {
    let session: StudioSession
    let project: ProductionProject
    let screenplay: ProductionScreenplay
    let selection: ClosedRange<Int>

    var body: some View {
        let scenes = screenplay.scenes(at: selection.lowerBound).compactMap { id in
            project.scenes.firstIndex { $0.id == id }
        }
        if scenes.isEmpty {
            if let heading = screenplay.script.passages[selection.lowerBound].heading,
               screenplay.targets(at: heading).isEmpty {
                let name = ScreenplayShotDraft.sceneName(screenplay.script.passages[heading].text)
                VStack(alignment: .leading, spacing: 8) {
                    Divider()
                    Text("This heading has no scene yet").font(.callout.weight(.semibold))
                    Button("Create scene") { session.createScene(forHeading: heading) }.disabled(!project.isWritable)
                    Text("Adds “\(name)” to the film and links it to the heading.")
                        .font(.caption).foregroundStyle(StudioStyle.supportingText)
                }
            }
        } else if ScreenplayShotDraft(screenplay.script, selection) != nil {
            VStack(alignment: .leading, spacing: 8) {
                Divider()
                Text("Plan a new shot").font(.callout.weight(.semibold))
                ForEach(scenes, id: \.self) { index in
                    let scene = project.scenes[index]
                    if scenes.count > 1 { Text("\(index + 1). \(scene.name)").font(.caption) }
                    HStack {
                        Button("Plan shot") { session.planShot(from: selection, in: scene.id, blocking: false) }
                            .help("Add a shot with these words and open its Setup")
                        Button("Block shot") { session.planShot(from: selection, in: scene.id, blocking: true) }
                            .help("Add a shot with these words and open it in Blockout")
                    }.disabled(!project.isSceneWritable(scene.id))
                }
                Text(
                    "Its words go into the shot’s notes in Blockout, and the passage is linked to it."
                )
                .font(.caption).foregroundStyle(StudioStyle.supportingText)
            }
        }
    }
}
