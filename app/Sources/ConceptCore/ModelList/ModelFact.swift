import Foundation

/// One thing a model may need to know about a film or a training set, with its name and where it came from. Studio's
/// buttons and a connected agent are told the same facts.
public struct ModelFact: Sendable, Equatable {
    /// The names `ModelList.json` uses for the facts a job wants.
    public enum Kind: String, CaseIterable, Sendable {
        /// Who and what the shot uses, with their descriptions.
        case references
        /// Who wears what in the scene.
        case wardrobe
        /// The passages of the screenplay linked to the shot.
        case script
        case shotBefore, shotAfter
        /// Why takes of the shot were rejected, in the director's words.
        case rejections
        case takeFrames
        /// Pictures from Cast & World.
        case worldPictures
        /// The sound of a whole cut, mixed as it plays.
        case cutSound
        /// The captions in a training set.
        case captions
        /// Parts of the manual that ships in the app.
        case manual

        /// For a person, when the fact itself could not be read.
        public var title: String {
            switch self {
            case .references: "References"
            case .wardrobe: "Wardrobe"
            case .script: "Script"
            case .shotBefore: "Shot before"
            case .shotAfter: "Shot after"
            case .rejections: "Rejected takes"
            case .takeFrames: "Frames from the take"
            case .worldPictures: "Cast & World pictures"
            case .cutSound: "Sound of the cut"
            case .captions: "Captions"
            case .manual: "User manual"
            }
        }
    }

    public let kind: Kind
    /// What a person and a model call it, such as “Shot 3”.
    public let name: String
    /// Where it came from, such as “The shot before”.
    public let source: String
    public let content: UserContent

    public init(_ kind: Kind, name: String, source: String, content: UserContent) {
        self.kind = kind
        self.name = name
        self.source = source
        self.content = content
    }

    public init(_ kind: Kind, name: String, source: String, text: String) {
        self.init(kind, name: name, source: source, content: .text(text))
    }

    /// Nil for a picture or a recording.
    public var text: String? {
        if case let .text(text) = content { return text }
        return nil
    }

    /// What a model has to take in to be given it. Nil for text.
    public var media: ModelMedia? {
        switch content {
        case .text: nil
        case .image: .pictures
        case .video: .clips
        case .audio: .sound
        }
    }

    /// Counted in characters. A picture, clip or recording counts as much as the text it costs about the same as.
    var size: Int {
        name.count + source.count + (text?.count ?? Self.mediaSize)
    }

    static let mediaSize = 4000

    /// The fact as a model reads it, under its name.
    var message: [UserContent] {
        let heading = "Fact: \(name)\nFrom: \(source)"
        guard let text else { return [.text(heading), content] }
        return [.text(heading + "\n\n" + text)]
    }
}

/// The facts one request carries, and the ones it doesn't.
public struct ModelFacts: Sendable, Equatable {
    public enum Problem: Sendable, Equatable {
        case noRoom
        /// The chosen model can't look at it or hear it.
        case cannotTake(ModelMedia)
        case unreadable(String)
    }

    public struct LeftOut: Sendable, Equatable {
        public let name: String
        public let reason: Problem
    }

    public internal(set) var sent: [ModelFact] = []
    public internal(set) var leftOut: [LeftOut] = []

    public init() {}
}
