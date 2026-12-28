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

    /// The passage as it was when the link was confirmed.
    struct Saved: Codable, Equatable {
        let revision: String
        let line: Int
        let kind: Screenplay.Kind
        let text: String
        var speaker: String?
        var heading: String?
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
    /// The words of every script a link was confirmed in, by revision. A rewrite replaces the file, and a passage
    /// can only be told from others like it by comparing the two scripts whole.
    var scripts: [String: String] = [:]
    /// The character in Cast & World for a name in the script, as the director said.
    var speakers: [String: UUID] = [:]
}

extension ScreenplayLinks {
    /// A file from before a field was added has nothing to say about it.
    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        version = try box.decode(Int.self, forKey: .version)
        source = try box.decodeIfPresent(String.self, forKey: .source)
        links = try box.decode([Link].self, forKey: .links)
        scripts = try box.decodeIfPresent([String: String].self, forKey: .scripts) ?? [:]
        speakers = try box.decodeIfPresent([String: UUID].self, forKey: .speakers) ?? [:]
    }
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

    /// Where each link's words are now, and the links of each passage.
    private var places: [UUID: Int] = [:]
    private var linked: [Int: [ScreenplayLinks.Link]] = [:]
    private var earlier: [String: Earlier] = [:]

    /// A script that links were confirmed in before the file changed.
    private struct Earlier {
        let lines: [Int: Int]
        let rewrite: ScreenplayRewrite

        init(_ old: Screenplay, now: Screenplay) {
            lines = Dictionary(old.passages.enumerated().map { ($1.line, $0) }) { first, _ in first }
            rewrite = ScreenplayRewrite(from: old, to: now)
        }
    }

    var name: String {
        URL(fileURLWithPath: source).lastPathComponent
    }

    /// Where a link points in the script on disk. Nil when a rewrite left that in doubt: a word like KNOCK. can be
    /// on several lines, so Studio keeps the link and asks.
    func index(of link: ScreenplayLinks.Link) -> Int? {
        places[link.id]
    }

    private mutating func place() {
        places = [:]
        linked = [:]
        for link in record.links {
            guard let old = earlier[link.passage.revision], let index = old.lines[link.passage.line],
                  let place = old.rewrite.places[index] else { continue }
            places[link.id] = place
            linked[place, default: []].append(link)
        }
    }

    var needingReview: [ScreenplayLinks.Link] {
        record.links.filter { index(of: $0) == nil }
    }

    /// Links confirmed in an earlier script that still have their passage.
    var keptThroughRewrite: Int {
        record.links.count { $0.passage.revision != script.revision && index(of: $0) != nil }
    }

    /// What became of a link's words, for one that needs review.
    func doubt(about link: ScreenplayLinks.Link) -> ScreenplayRewrite.Doubt {
        guard let old = earlier[link.passage.revision], let index = old.lines[link.passage.line] else { return .gone }
        return old.rewrite.doubt(about: index)
    }

    func link(at index: Int) -> ScreenplayLinks.Link? {
        linked[index]?.first
    }

    func targets(at index: Int) -> [ScreenplayLinks.Target] {
        (linked[index] ?? []).flatMap(\.targets).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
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
        let old = linked[index] ?? []
        guard targets != self.targets(at: index) else { return }
        var updated = record
        updated.source = source
        updated.links.removeAll { link in old.contains { $0.id == link.id } }
        if !targets.isEmpty {
            updated.links.append(.init(id: old.first?.id ?? UUID(), passage: saved(index), targets: targets))
        }
        keep(updated)
    }

    /// Gives a link that needs review to the passage the director picked for it.
    mutating func confirm(_ id: UUID, at index: Int) {
        guard let link = record.links.first(where: { $0.id == id }), self.index(of: link) == nil else { return }
        let all = targets(at: index) + link.targets
        removeLink(id)
        self.link(index, to: all)
    }

    /// Keeps the words of the scripts that links were confirmed in, and of no others.
    private mutating func keep(_ updated: ScreenplayLinks) {
        var updated = updated
        updated.scripts[script.revision] = script.text
        let used = Set(updated.links.map(\.passage.revision))
        updated.scripts = updated.scripts.filter { used.contains($0.key) }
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

    mutating func cast(_ speaker: String, as character: UUID) {
        var updated = record
        updated.source = source
        updated.speakers[speaker] = character
        record = updated
    }

    mutating func removeLink(_ id: UUID) {
        var updated = record
        updated.links.removeAll { $0.id == id }
        keep(updated)
    }

    private func saved(_ index: Int) -> ScreenplayLinks.Saved {
        let passage = script.passages[index]
        return .init(
            revision: script.revision, line: passage.line, kind: passage.kind, text: passage.text,
            speaker: passage.speaker, heading: script.heading(of: index)?.text
        )
    }

    init(source: String, script: Screenplay, record: ScreenplayLinks) {
        self.source = source
        self.script = script
        self.record = record
        earlier = record.scripts.filter { $0.key != script.revision }.reduce(into: [:]) { found, old in
            found[old.key] = Earlier(Screenplay(text: old.value, revision: old.key), now: script)
        }
        earlier[script.revision] = Earlier(script, now: script)
        place()
    }
}
