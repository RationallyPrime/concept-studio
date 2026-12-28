import ConceptCore
import Foundation
import PrevisCore

/// What `screenplay.json` holds: the links a director confirmed between the script and the film. It sits beside
/// `production.json`, so confirming a link can't change a scene, a take or a cut.
struct ScreenplayLinks: Codable, Equatable {
    static let currentVersion = 1

    /// A whole scene when there is no shot.
    struct Target: Codable, Hashable {
        let sceneID: SceneID
        var shotID: ShotID?
    }

    /// The passage as it was when the link was confirmed. A rewrite replaces the script, so whatever it takes to
    /// recognise the passage afterwards has to be kept here.
    struct Saved: Codable, Equatable {
        let revision: String
        let line: Int
        let kind: Screenplay.Kind
        let text: String
        var speaker: String?
        var heading: String?
        var before: String?
        var after: String?
    }

    struct Link: Codable, Equatable, Identifiable {
        let id: UUID
        let passage: Saved
        var targets: [Target]
    }

    var version = Self.currentVersion
    /// The script in the film's folder. Nil until there is a reason to remember one.
    var source: String?
    var links: [Link] = []
}

/// A film's script with its confirmed links. The window, Terminal and the connector all ask this one.
struct ProductionScreenplay {
    static let folder = "Screenplay"
    static let recordName = "screenplay.json"

    let source: String
    let script: Screenplay
    private(set) var record: ScreenplayLinks {
        didSet { place() }
    }

    /// Each link's passage, and each passage's link.
    private var places: [UUID: Int] = [:]
    private var linked: [Int: ScreenplayLinks.Link] = [:]

    var name: String {
        URL(fileURLWithPath: source).lastPathComponent
    }

    /// Where a link points in the script on disk. Nil when the script isn't the one the link was confirmed in:
    /// Studio then keeps the link and asks, because a word like KNOCK. can be on several lines.
    func index(of link: ScreenplayLinks.Link) -> Int? {
        places[link.id]
    }

    private mutating func place() {
        places = [:]
        linked = [:]
        let lines = Dictionary(script.passages.enumerated().map { ($1.line, $0) }) { first, _ in first }
        for link in record.links where link.passage.revision == script.revision {
            guard let index = lines[link.passage.line], script.passages[index].text == link.passage.text
            else { continue }
            places[link.id] = index
            linked[index] = link
        }
    }

    var needingReview: [ScreenplayLinks.Link] {
        record.links.filter { index(of: $0) == nil }
    }

    func link(at index: Int) -> ScreenplayLinks.Link? {
        linked[index]
    }

    func targets(at index: Int) -> [ScreenplayLinks.Target] {
        link(at: index)?.targets ?? []
    }

    /// The scenes confirmed for a passage, its own or else those of the heading above it.
    func scenes(at index: Int) -> [SceneID] {
        let own = targets(at: index)
        let from = own.isEmpty ? script.passages[index].heading.map(targets) ?? [] : own
        return from.map(\.sceneID).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }

    /// Links from these passages to scenes and shots the film no longer has.
    func missing(from scenes: [PrevisScene], in selection: ClosedRange<Int>) -> [ScreenplayLinks.Target] {
        selection.flatMap(targets).reduce(into: []) { found, target in
            let scene = scenes.first { $0.id == target.sceneID }
            let exists = scene.map { scene in
                target.shotID.map { id in scene.shots.contains { $0.id == id } } ?? true
            } ?? false
            if !exists, !found.contains(target) { found.append(target) }
        }
    }

    /// Passages linked to a shot, or to a scene or any shot in it.
    func passages(for scene: SceneID, shot: ShotID? = nil) -> [Int] {
        record.links.filter { link in
            link.targets.contains { $0.sceneID == scene && (shot == nil || $0.shotID == shot) }
        }.compactMap(index).sorted()
    }

    /// Replaces what a passage is linked to. No targets removes the link.
    mutating func link(_ index: Int, to targets: [ScreenplayLinks.Target]) {
        let targets = targets.reduce(into: [ScreenplayLinks.Target]()) { if !$0.contains($1) { $0.append($1) } }
        var updated = record
        updated.source = source
        if let old = updated.links.firstIndex(where: { places[$0.id] == index }) {
            if targets.isEmpty { updated.links.remove(at: old) } else { updated.links[old].targets = targets }
        } else if !targets.isEmpty {
            updated.links.append(.init(id: UUID(), passage: saved(index), targets: targets))
        }
        record = updated
    }

    /// Passages linked to different shots keep their differences when they are changed together.
    mutating func change(
        _ passages: ClosedRange<Int>, adding added: Set<ScreenplayLinks.Target>,
        removing removed: Set<ScreenplayLinks.Target>
    ) {
        let new = added.sorted { ($0.sceneID, $0.shotID ?? "") < ($1.sceneID, $1.shotID ?? "") }
        for index in passages {
            link(index, to: targets(at: index).filter { !removed.contains($0) } + new)
        }
    }

    mutating func removeLink(_ id: UUID) {
        record.links.removeAll { $0.id == id }
    }

    private func saved(_ index: Int) -> ScreenplayLinks.Saved {
        let passage = script.passages[index]
        func text(_ other: Int) -> String? {
            script.passages.indices.contains(other) ? script.passages[other].text : nil
        }
        return .init(
            revision: script.revision, line: passage.line, kind: passage.kind, text: passage.text,
            speaker: passage.speaker, heading: script.heading(of: index)?.text,
            before: text(index - 1), after: text(index + 1)
        )
    }

    init(source: String, script: Screenplay, record: ScreenplayLinks) {
        self.source = source
        self.script = script
        self.record = record
        place()
    }
}
