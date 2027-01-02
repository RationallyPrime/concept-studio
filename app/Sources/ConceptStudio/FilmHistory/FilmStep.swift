import Foundation
import PrevisCore

/// Where in a film something changed, so a person can be told, and taken there.
struct FilmPlace: Codable, Equatable {
    /// As the person knows it: “Kitchen, Shot 4”.
    let title: String
    var scene: SceneID?
    var shot: ShotID?
    /// In Cast & World.
    var appearance: UUID?
}

/// What a save is called in the Undo menu, who made it and where.
struct FilmChange {
    enum Author: String, Codable { case person, agent }

    /// Steps with the same key, each soon after the one before, count as one: typing in a field, or moving a slider.
    struct Joining: Equatable {
        let key: String
        let within: TimeInterval
        /// False for an edit that starts a step others can join, like the first of several key presses.
        var continues = true
    }

    /// What the connected AI app calls itself, for the steps it makes. Set around its saves.
    @TaskLocal static var app: String?

    /// Follows “Undo” in the menu, as in “Choose take”.
    var name: String
    var author = Author.person
    var place: FilmPlace
    var joining: Joining?
}

/// One step of a film's Undo, as it is kept on disk.
struct FilmStep: Codable, Equatable {
    static let currentVersion = 1

    struct Part: Codable, Equatable {
        let path: String
        let delta: JSONDelta
    }

    var version = Self.currentVersion
    let name: String
    let author: FilmChange.Author
    /// The connected AI app's own name, when it made the step and gave one.
    var app: String?
    let place: FilmPlace
    let date: Date
    var joinKey: String?
    /// The step this one grew out of. It goes when this one is finished.
    var replaces: Int?
    let parts: [Part]
    /// Only the last save of a step that grew. After a crash, that is what has to be finished.
    var lastSave: [Part]?
}
