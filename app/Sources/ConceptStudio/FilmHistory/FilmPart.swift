import ConceptCore
import CryptoKit
import Foundation
import PrevisCore

/// One part of a film, by address: “scenes/<scene>/shots/<shot>/text”, or “world/<appearance>/description”.
enum FilmPart: Equatable {
    case shotText(SceneID, ShotID)
    /// The words that describe one appearance in Cast & World.
    case description(UUID)
    case cut(SceneID)
    case blockout(SceneID)
    case cast(SceneID)
    case style(SceneID)
    /// A character, location or artifact with all its appearances.
    case entry(UUID)
    case scriptLinks

    /// What a part holds. The version is made from the contents, so equal contents always have the same one.
    struct Text: Equatable {
        let text: String
        let version: String

        init(_ text: String) {
            self.text = text
            version = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        }

        init(_ text: String, version: String) {
            self.text = text
            self.version = version
        }
    }

    var address: String {
        switch self {
        case let .shotText(scene, shot): "scenes/\(scene)/shots/\(shot)/text"
        case let .description(id): "world/\(id.uuidString)/description"
        case let .cut(scene): "scenes/\(scene)/cut"
        case let .blockout(scene): "scenes/\(scene)/blockout"
        case let .cast(scene): "scenes/\(scene)/cast"
        case let .style(scene): "scenes/\(scene)/style"
        case let .entry(id): "world/\(id.uuidString)"
        case .scriptLinks: "script/links"
        }
    }

    init?(address: String) {
        let parts = address.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let found: Self? = switch (parts.first, parts.count) {
        case ("scenes", 5): .shotText(parts[1], parts[3])
        case ("scenes", 3): [.cut(parts[1]), .blockout(parts[1]), .cast(parts[1]), .style(parts[1])]
            .first { $0.address == address }
        case ("world", 3): UUID(uuidString: parts[1]).map(Self.description)
        case ("world", 2): UUID(uuidString: parts[1]).map(Self.entry)
        case ("script", 2): .scriptLinks
        default: nil
        }
        guard let found, found.address.caseInsensitiveCompare(address) == .orderedSame else { return nil }
        self = found
    }

    /// How a sentence about it starts.
    var subject: String {
        switch self {
        case .shotText: "The shot text"
        case .description: "The description"
        case .cut: "The cut"
        case .blockout: "The Blockout scene"
        case .cast: "The scene’s cast"
        case .style: "The scene’s style"
        case .entry: "Cast & World"
        case .scriptLinks: "The script’s links"
        }
    }

    static func text(of edit: SceneEdit) throws -> Text {
        try Text(FilmFile.json(edit).pythonDumps(), version: edit.revision())
    }
}

extension ProductionProject {
    /// What a part of the film holds now, and the version a change to it has to name.
    func read(_ part: FilmPart) throws -> FilmPart.Text {
        func json(_ value: some Encodable) throws -> FilmPart.Text {
            try FilmPart.Text(FilmFile.json(value).pythonDumps())
        }
        let project = try Self.open(at: directory)
        switch part {
        case let .shotText(scene, shot):
            let found = try project.planned(shot, in: scene)
            return FilmPart.Text(found.plan.shotText(for: found.shot))
        case let .description(id): return try FilmPart.Text(project.appearance(id).description)
        case let .cut(scene): return try FilmPart.text(of: project.edit(for: scene))
        case let .blockout(scene): return try json(project.scene(scene))
        case let .cast(scene): return try json(project.sceneCast(project.scene(scene).id))
        case let .style(scene): return try FilmPart.Text(project.style(for: project.scene(scene).id).rawValue)
        case let .entry(id):
            guard let entry = project.entries.first(where: { $0.id == id }) else {
                throw StudioError.message("This character, location or artifact is no longer in Cast & World.")
            }
            return try json(entry)
        case .scriptLinks: return try json(project.screenplay()?.record ?? ScreenplayLinks())
        }
    }

    /// Changes the words of one part of the film, as one step of its Undo. Refused with `FilmConflict`, which holds
    /// the current words and their version, when they aren't the ones `version` names.
    ///
    /// Shot text and descriptions are words, so they change here. The other parts have rules of their own: choose a
    /// take or trim with `commitChoice` and `saveEdit`, and link the script with `saveScreenplay`. Those take the same
    /// author and name, and land in the same Undo.
    @discardableResult
    func change(
        _ part: FilmPart, to text: String, basedOn version: String, by author: FilmChange.Author, named name: String
    ) throws -> FilmPart.Text {
        try requireWritable()
        let place: FilmPlace = switch part {
        case let .shotText(scene, shot): self.place(scene, shot: shot)
        case let .description(id): try appearance(id).place
        default: throw StudioError.message("\(part.subject) can’t be changed by writing it as text.")
        }
        return try history.save(FilmChange(name: name, author: author, place: place)) { film in
            let current = try read(part)
            guard current.version == version else { throw FilmConflict(part, now: current, at: place) }
            guard current.text != text else { return current }
            var project = try Self.open(at: directory)
            if case let .shotText(scene, shot) = part {
                try project.requireWritableScene(scene)
                let found = try project.planned(shot, in: scene)
                var plan = found.plan
                plan.writtenShot = text
                try film.write(FilmFile.json(plan), to: .plan(scene, shot))
            } else if case let .description(id) = part {
                var asset = try project.appearance(id)
                asset.description = text
                try project.storeAsset(asset)
            }
            return FilmPart.Text(text)
        }
    }

    private func scene(_ id: SceneID) throws -> PrevisScene {
        try requireNotBroken(id)
        guard let scene = scenes.first(where: { $0.id == id }) else {
            throw StudioError.message("This scene is no longer in the film.")
        }
        return scene
    }

    private func planned(_ shotID: ShotID, in sceneID: SceneID) throws -> (shot: Shot, plan: ShotPlan) {
        let scene = try scene(sceneID)
        guard let shot = scene.shots.first(where: { $0.id == shotID }) else {
            throw StudioError.message("This shot is no longer in the scene.")
        }
        return try (shot, plan(sceneID: sceneID, shot: shot, scene: scene))
    }

    private func appearance(_ id: UUID) throws -> ProductionAsset {
        guard let asset = assets.first(where: { $0.id == id }) else {
            throw StudioError.message("This is no longer in Cast & World.")
        }
        return asset
    }
}
