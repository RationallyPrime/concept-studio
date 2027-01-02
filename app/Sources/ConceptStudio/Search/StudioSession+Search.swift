import ConceptCore
import Foundation
import PrevisCore

extension StudioSession {
    /// Reads everything the search box looks through: the open film, the captions of the set open in the window and
    /// of the other sets its Cast & World uses.
    func searchCorpus() async -> SearchCorpus {
        // What was just typed is saved first, so it is found.
        _ = flushShots()
        let film = production
        var corpus = if let film { await SearchCorpus.reading(film) } else { SearchCorpus() }
        if let project {
            // A caption being edited is searched as it reads on screen.
            corpus.add(captions: (project.images + project.excludedImages).compactMap { image in
                let text = captionDraft(for: image).text
                return text.isBlank ? nil : ModelFact(.captions, name: image.id, source: "Caption", text: text)
            }, set: project.directory.lastPathComponent, adapter: nil)
        }
        let others = Set(film?.assets.compactMap(\.adapterID) ?? []).subtracting([adapterID].compactMap(\.self))
        for id in others.sorted(by: { $0.uuidString < $1.uuidString }) {
            do {
                let folder = try adapterLibrary.resolve(id)
                let scoped = folder.startAccessingSecurityScopedResource()
                defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
                let set = try await TrainingSet.open(folder)
                corpus.add(
                    captions: SetFacts(project: set.project).captions(), set: folder.lastPathComponent, adapter: id
                )
            } catch {
                corpus.unread += 1
            }
        }
        return corpus
    }

    /// Goes to what a search result is about.
    func go(to target: SearchTarget) {
        switch target {
        case let .scene(scene): openScene(scene)
        case let .shot(scene, shot): openScene(scene, shotID: shot)
        case let .blockout(scene, shot):
            openScene(scene, shotID: shot)
            if showsSteps(for: shot, in: scene) { editingBlockout = true }
        case let .take(scene, shot, take):
            openScene(scene, shotID: shot)
            guard showsSteps(for: shot, in: scene) else { return }
            if let take { shown.takeToShow = .init(scene: scene, shot: shot, take: take) }
            showShotStep(.takes)
        case let .passage(id):
            selectScreenplay()
            guard let script = screenplay.screenplay?.script, let index = id.flatMap(script.index(of:)) else { return }
            screenplay.select(script.speech(at: index))
        case let .world(id):
            selectCast()
            shown.castToShow = id
        case let .caption(adapter, image):
            let show: @MainActor () -> Void = {
                self.showTraining(.review)
                self.shown.captionToShow = image
            }
            if let adapter, adapter != adapterID { openAdapter(adapter, then: show) } else { show() }
        }
    }
}
