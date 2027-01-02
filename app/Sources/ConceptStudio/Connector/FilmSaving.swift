import Foundation
import MCP
import PrevisCore

/// What the save tool writes in a film: shot text, World descriptions and the script's links. Everything goes through
/// the functions the window saves with, so a change is one step of the film's Undo and a stale one is refused.
/// Nothing here spends or approves anything.
@MainActor struct FilmSaving {
    let project: ProductionProject

    private struct Saved: Encodable {
        var saved = true
        let address: String
        let version: String
    }

    private var reading: FilmReading {
        FilmReading(project: project)
    }

    func words(_ text: String, at part: FilmPart, basedOn version: String) throws -> CallTool.Result {
        let name = if case .shotText = part { "Edit shot text" } else { "Edit description" }
        do {
            let saved = try project.change(part, to: text, basedOn: version, by: .agent, named: name)
            return try AgentReply.result(Saved(address: part.address, version: saved.version))
        } catch let conflict as FilmConflict {
            return try AgentReply.refusal(.init(
                why: "\(part.subject) has changed since you read it, so nothing was saved.", address: part.address,
                version: conflict.current.version, now: conflict.current.text
            ))
        }
    }

    /// Replaces what each passage is linked to. No targets takes its links away.
    func links(passages: [String], targets: [String], basedOn version: String) throws -> CallTool.Result {
        let original = try reading.requireScreenplay()
        guard try reading.linksVersion(original) == version else { return try stale(original) }
        let targets = try targets.map(target)
        var updated = original
        for address in passages {
            guard case let .passage(id) = try FilmAddress(address), let index = original.script.index(of: id) else {
                throw StudioError.message(
                    "There is no passage at “\(address)”. The screenplay may have changed, so read it again."
                )
            }
            updated.link(index, to: targets)
        }
        do {
            try project.saveScreenplay(updated, replacing: original, by: .agent)
        } catch is FilmConflict {
            return try stale(reading.requireScreenplay())
        }
        return try AgentReply.result(Saved(
            address: FilmPart.scriptLinks.address, version: reading.linksVersion(reading.requireScreenplay())
        ))
    }

    private func stale(_ screenplay: ProductionScreenplay) throws -> CallTool.Result {
        let links = try reading.links(screenplay)
        return try AgentReply.refusal(.init(
            why: "The script’s links have changed since you read them, so nothing was saved.", address: links.address,
            version: links.version, links: links
        ))
    }

    private func target(_ address: String) throws -> ScreenplayLinks.Target {
        switch try FilmAddress(address) {
        case let .scene(scene):
            _ = try project.editableScene(scene)
            return .init(sceneID: scene)
        case let .shot(scene, shot):
            guard try project.editableScene(scene).shots.contains(where: { $0.id == shot }) else {
                throw StudioError.message("There is no shot at “\(address)”.")
            }
            return .init(sceneID: scene, shotID: shot)
        default:
            throw StudioError.message("Link words to a scene or a shot, not “\(address)”.")
        }
    }
}
