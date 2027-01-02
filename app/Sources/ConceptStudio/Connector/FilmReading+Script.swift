import Foundation

/// The screenplay and the links the film keeps to it.
extension FilmReading {
    struct Passage: Encodable {
        let address: String
        let kind: Screenplay.Kind
        let text: String
        let speaker: String?
        /// The scenes and shots these words are linked to.
        let linkedTo: [String]?
    }

    struct Link: Encodable {
        /// Absent when a rewrite left the words in doubt.
        let passage: String?
        let text: String
        let linkedTo: [String]
    }

    struct Links: Encodable {
        let address: String
        let version: String
        let links: [Link]
    }

    struct LinksVersion: Encodable {
        let address: String
        let version: String
    }

    struct Script: Encodable {
        let address: String
        let screenplay: String
        let passages: [Passage]
        /// Give this version to save new links.
        let links: LinksVersion
        let linksToReview: [Link]
    }

    private struct WholeScript: Encodable {
        let script: Script
        let leftOut: [String]

        func encode(to encoder: any Encoder) throws {
            try Merged(first: script, second: ["leftOut": leftOut]).encode(to: encoder)
        }
    }

    func requireScreenplay() throws -> ProductionScreenplay {
        guard let screenplay = try project.screenplay() else {
            throw StudioError.message("This film has no screenplay. The director can add one in Studio.")
        }
        return screenplay
    }

    func wholeScript() throws -> String {
        let screenplay = try requireScreenplay()
        return try ReplyRoom.reply { room in
            let script = try script(screenplay, into: &room)
            return WholeScript(script: script, leftOut: room.leftOut)
        }
    }

    /// Every passage that fits. The rest are named by the scene heading they are under.
    func script(_ screenplay: ProductionScreenplay, into room: inout ReplyRoom) throws -> Script {
        let script = screenplay.script
        let passages = script.passages.indices.map { index in
            let passage = script.passages[index]
            let targets = screenplay.targets(at: index)
            let heading = script.heading(of: index).map { FilmAddress.passage($0.id).address }
            return (heading: heading, passage: Passage(
                address: FilmAddress.passage(passage.id).address, kind: passage.kind, text: passage.text,
                speaker: passage.speaker, linkedTo: targets.isEmpty ? nil : targets.map(address)
            ))
        }
        let before = room.leftOut.count
        let kept = try room.keep(passages.map(\.passage), address: \.address)
        // A list of every passage left out would be as long as the script.
        if kept.count < passages.count {
            room.replaceLeftOut(
                after: before, with: passages.dropFirst(kept.count).map { $0.heading ?? $0.passage.address }
            )
        }
        return try Script(
            address: FilmAddress.script.address, screenplay: screenplay.name, passages: kept,
            links: .init(address: FilmPart.scriptLinks.address, version: linksVersion(screenplay)),
            linksToReview: screenplay.needingReview.map { link($0, in: screenplay) }
        )
    }

    /// One passage or one heading's scene, with its takes, its place in the cut and who says it.
    func passage(_ id: String) async throws -> String {
        let script = try requireScreenplay().script
        let isHeading = script.index(of: id).map { script.passages[$0].kind == .heading } == true
        return try await AgentReply.json(project.answer(isHeading ? .heading(id) : .passage(id)))
    }

    func links(_ screenplay: ProductionScreenplay) throws -> Links {
        try Links(
            address: FilmPart.scriptLinks.address, version: linksVersion(screenplay),
            links: screenplay.record.links.map { link($0, in: screenplay) }
        )
    }

    /// The version `read(.scriptLinks)` gives for the same links.
    func linksVersion(_ screenplay: ProductionScreenplay) throws -> String {
        try FilmPart.Text(FilmFile.json(screenplay.record).pythonDumps()).version
    }

    private func link(_ link: ScreenplayLinks.Link, in screenplay: ProductionScreenplay) -> Link {
        Link(
            passage: screenplay.index(of: link)
                .map { FilmAddress.passage(screenplay.script.passages[$0].id).address },
            text: link.passage.text, linkedTo: link.targets.map(address)
        )
    }

    private func address(_ target: ScreenplayLinks.Target) -> String {
        target.shotID.map { FilmAddress.shot(target.sceneID, $0).address }
            ?? FilmAddress.scene(target.sceneID).address
    }
}
