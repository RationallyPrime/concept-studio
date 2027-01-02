import Foundation
import MCP
import ShotsMedia

// What each tool does.

extension StudioConnector {
    func read(_ arguments: ConnectorReadArguments, app: String?) async throws -> String {
        if let words = arguments.find {
            return try await find(words, arguments)
        }
        if let id = arguments.set {
            guard arguments.film == nil else { throw StudioError.message("Give a film or a set, not both.") }
            return try await set(id) { try $0.read(id: id, at: arguments.at) }
        }
        guard let id = arguments.film else {
            if arguments.at == "setup" { return try await setupReport(app: app) }
            guard arguments.at == nil else { throw StudioError.message("Say which film or set that address is in.") }
            return try await list()
        }
        if let address = arguments.at {
            let address = try FilmAddress(address)
            return try await film(id) { try await FilmReading(project: $0).part(address) }
        }
        _ = try path(id)
        let selected = await selection(id, app: app)
        return try await film(id) { try FilmReading(project: $0).film(id: id, selected: selected) }
    }

    private func find(_ words: String, _ arguments: ConnectorReadArguments) async throws -> String {
        guard arguments.at == nil, (arguments.film == nil) != (arguments.set == nil) else {
            throw StudioError.message("To find words, give a film or a set, and no at.")
        }
        if let id = arguments.set { return try await set(id) { try $0.find(words) } }
        return try await film(arguments.film) { try await SearchReply.json(.reading($0), find: words) }
    }

    func look(_ arguments: ConnectorLookArguments) async throws -> [ContentBlock] {
        if let id = arguments.set {
            guard arguments.film == nil else { throw StudioError.message("Give a film or a set, not both.") }
            return try await set(id) { try await $0.look(at: arguments.at, show: arguments.show) }
        }
        let address = try FilmAddress(arguments.at)
        return try await film(arguments.film) {
            try await FilmPictures(project: $0).content(address, show: arguments.show)
        }
    }

    func save(_ arguments: ConnectorSaveArguments, app: String?) async throws -> CallTool.Result {
        let text = arguments.text, version = arguments.version
        let linking = arguments.passages != nil || arguments.targets != nil
        if let id = arguments.set {
            guard arguments.film == nil else { throw StudioError.message("Give a film or a set, not both.") }
            guard let text, !linking else { throw StudioError.message("Give the caption in text.") }
            return try await set(id) { try await $0.save(text, at: arguments.at, basedOn: version, by: app) }
        }
        let address = try FilmAddress(arguments.at)
        return try await film(arguments.film) { project in
            let saving = FilmSaving(project: project)
            switch address {
            case .part(.scriptLinks):
                guard let passages = arguments.passages, let targets = arguments.targets, text == nil else {
                    throw StudioError.message("For the script’s links give passages and targets, and no text.")
                }
                return try saving.links(passages: passages, targets: targets, basedOn: version)
            case let .part(part):
                switch part {
                case .shotText, .description:
                    guard let text, !linking else { throw StudioError.message("Give the new words in text.") }
                    return try saving.words(text, at: part, basedOn: version)
                default: break
                }
            default: break
            }
            throw StudioError.message(
                "save writes shot text, World descriptions, the script’s links and captions. Use choose_take or trim "
                    + "to change the cut. Nothing was saved."
            )
        }
    }

    // MARK: The cut

    private struct CutAnswer: Encodable {
        let saved: Bool
        /// Of the cut as it is saved now.
        let version: String
        let movedTrims: [String]
        /// As saved, or as it would be.
        let cut: FilmReading.Cut
    }

    func choose(_ arguments: ConnectorChooseArguments) async throws -> CallTool.Result {
        guard case let .take(scene, shot, take) = try FilmAddress(arguments.at) else {
            throw StudioError.message("Give the address of a take, as read of the scene lists it.")
        }
        return try await film(arguments.film) { project in
            try project.requireTake(take, shot: shot, in: scene)
            do {
                return try await answer(project.chooseTake(
                    take, shot: shot, scene: scene, version: arguments.version,
                    acceptMovedTrims: arguments.acceptMovedTrims == true, save: arguments.dryRun != true, by: .agent
                ), in: project)
            } catch let moved as MovedTrims {
                return try AgentReply.refusal(.init(
                    why: "Nothing was saved, because choosing this take moves these trims. Add accept_moved_trims to "
                        + "choose it, or dry_run to see the resulting cut.",
                    movedTrims: moved.trims
                ))
            } catch is FilmConflict {
                return try await staleCut(scene, in: project)
            }
        }
    }

    func trim(_ arguments: ConnectorTrimArguments) async throws -> CallTool.Result {
        guard case let .placement(scene, placement) = try FilmAddress(arguments.at) else {
            throw StudioError.message("Give the address of a placement, as read of the scene lists it.")
        }
        return try await film(arguments.film) { project in
            do {
                return try await answer(project.trimPlacement(
                    placement, scene: scene, from: arguments.inFrame, upTo: arguments.outFrame,
                    version: arguments.version, save: arguments.dryRun != true, by: .agent
                ), in: project)
            } catch is FilmConflict {
                return try await staleCut(scene, in: project)
            }
        }
    }

    private func answer(_ change: CutChange, in project: ProductionProject) async throws -> CallTool.Result {
        let version = try (change.saved ? change.edit : change.previous).revision()
        return try await AgentReply.result(CutAnswer(
            saved: change.saved, version: version, movedTrims: change.movedTrims,
            cut: FilmReading(project: project).cut(change.scene.id, showing: change.edit, version: version)
        ))
    }

    private func staleCut(_ scene: String, in project: ProductionProject) async throws -> CallTool.Result {
        let cut = try await FilmReading(project: project).cut(scene)
        return try AgentReply.refusal(.init(
            why: "The cut has changed since you read it, so nothing was saved.", address: cut.address,
            version: cut.version, cut: cut
        ))
    }

    func export(_ arguments: ConnectorExportArguments) async throws -> CallTool.Result {
        var scene: String?
        if let address = arguments.at {
            guard case let .scene(id) = try FilmAddress(address) else {
                throw StudioError.message("Give the address of a scene, or leave at out for the whole film.")
            }
            scene = id
        }
        let codec: SceneCodec = arguments.codec == "prores" ? .proRes : .h264
        return try await film(arguments.film) { project in
            try project.requireWritable()
            let folder = project.directory.appendingPathComponent("Exports", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let written = try await project.exportMovie(
                scene: scene, codec: codec, subtitles: arguments.subtitles == true, version: nil, to: folder
            )
            return try AgentReply.result(["written": written.map { "Exports/" + $0.lastPathComponent }])
        }
    }

    // MARK: Lists and selection

    private func list() async throws -> String {
        var list = ConnectorListing()
        for entry in recents.entries {
            do {
                try await ProductionCommand.withFolder(at: entry.path, recents: recents) { folder in
                    switch try ProjectFolderKind.identify(at: folder) {
                    case .production:
                        try list.films.append(.init(
                            film: Self.id(for: entry.path), name: ProductionProject.open(at: folder).name,
                            lastOpened: entry.lastOpened
                        ))
                    case .adapter:
                        list.trainingSets.append(.init(
                            set: Self.setID(for: entry.path), name: folder.lastPathComponent,
                            lastOpened: entry.lastOpened
                        ))
                    case nil: list.unreachable += 1
                    }
                }
            } catch { list.unreachable += 1 }
        }
        return try AgentReply.json(list)
    }

    /// What the director has selected, which only the open window knows. A busy window doesn't hold up the reading.
    private func selection(_ film: String, app: String?) async -> SelectionReport {
        do {
            let answer = try await askWindow(.reportSelection, film: film, app: app, patience: 3)
            return try JSONDecoder().decode(SelectionReport.self, from: Data(answer.utf8))
        } catch WindowLink.Failure.closed {
            return SelectionReport(filmOpenInStudio: false)
        } catch {
            return SelectionReport(filmOpenInStudio: nil, note: error.localizedDescription)
        }
    }
}

private struct ConnectorListing: Encodable {
    struct Film: Encodable {
        let film: String
        let name: String
        let lastOpened: Date?
    }

    struct Training: Encodable {
        let set: String
        let name: String
        let lastOpened: Date?
    }

    var films: [Film] = []
    var trainingSets: [Training] = []
    /// Recent folders that have moved or can no longer be opened.
    var unreachable = 0
}
