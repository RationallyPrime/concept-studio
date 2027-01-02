import Foundation

/// The same search for an AI app, answered with the addresses `read` takes.
struct SearchReply: Encodable {
    struct Result: Encodable {
        let address: String
        let what: String
        let place: String
        let text: String
    }

    let results: [Result]
    let unreadable: Int
    let leftOut: [String]

    static func json(_ corpus: SearchCorpus, find words: String) throws -> String {
        let results = corpus.find(words).map { hit in
            Result(
                address: hit.target.address, what: hit.document.kind, place: hit.document.place, text: hit.excerpt
            )
        }
        return try ReplyRoom.reply { room in
            let kept = try room.keep(results, address: \.address)
            return Self(results: kept, unreadable: corpus.unread, leftOut: room.leftOut)
        }
    }
}

private extension SearchTarget {
    var address: String {
        switch self {
        case let .scene(scene): FilmAddress.scene(scene).address
        case let .shot(scene, shot), let .blockout(scene, shot), let .take(scene, shot, nil):
            FilmAddress.shot(scene, shot).address
        case let .take(scene, shot, take?): FilmAddress.take(scene, shot, take).address
        case let .passage(id): id.map { FilmAddress.passage($0).address } ?? FilmAddress.script.address
        case let .world(id): FilmAddress.worldItem(id).address
        case let .caption(_, image): TrainingSet.address(of: image)
        }
    }
}
