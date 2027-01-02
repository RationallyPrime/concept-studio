import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

/// The files that hold what a person wrote or decided in a film. Everything that saves one goes through
/// `FilmHistory`. Takes, pictures, recordings and receipts aren't here, so Undo can't reach them.
enum FilmFile: Hashable {
    /// The film's World, its defaults and the order of its scenes.
    case film
    case scriptLinks
    case cut(SceneID)
    case blockout(SceneID)
    case cast(SceneID)
    case style(SceneID)
    case plan(SceneID, ShotID)

    var path: String {
        switch self {
        case .film: ProjectFolderKind.production.rawValue
        case .scriptLinks: ProductionScreenplay.recordName
        case let .cut(scene): "scenes/\(scene)/scene.json"
        case let .blockout(scene): "scenes/\(scene)/shots.json"
        case let .cast(scene): "scenes/\(scene)/\(ProductionProject.sceneCastFile)"
        case let .style(scene): "scenes/\(scene)/\(ProductionProject.sceneStyleFile)"
        case let .plan(scene, shot): "scenes/\(scene)/shots/\(shot)/plan.json"
        }
    }

    /// Nil for any path this app wouldn't have written, so a damaged history can't name another file.
    init?(path: String) {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        let candidates: [Self] = switch parts.count {
        case 1: [.film, .scriptLinks]
        case 3: [.cut(parts[1]), .blockout(parts[1]), .cast(parts[1]), .style(parts[1])]
        case 5: [.plan(parts[1], parts[3])]
        default: []
        }
        guard let match = candidates.first(where: { $0.path == path }) else { return nil }
        self = match
    }

    /// The film and scene a Blockout file belongs to. Nil for the Blockout of an adapter project or a loose file.
    static func blockout(at url: URL) -> (film: URL, scene: SceneID)? {
        let url = url.standardizedFileURL, folder = url.deletingLastPathComponent(), scene = folder.lastPathComponent
        let film = folder.deletingLastPathComponent().deletingLastPathComponent()
        guard film.appendingPathComponent(Self.blockout(scene).path).path == url.path,
              FileManager.default.fileExists(atPath: ProjectFolderKind.production.recordURL(in: film).path)
        else { return nil }
        return (film, scene)
    }

    /// Everything that reads or writes one of these files gets its place from here, so a link inside the film can’t
    /// lead Studio out of it.
    func url(in film: URL) throws -> URL {
        guard Self(path: path) == self else { throw StudioError.message("Choose a shot inside this production.") }
        guard let url = ReferenceAssetCatalog.safeRelativeURL(path, base: film) else {
            throw StudioError.message(
                "“\(path)” is a link to another place, so Studio didn’t open or change it. "
                    + "Put the real files in this film’s folder instead."
            )
        }
        return url
    }

    /// Lists that stand for a set. Swift writes them in a new order each time, which would look like a change.
    private static let sets: Set = ["branches", "retained", "retainedAppearances"]

    static func json(_ value: some Encodable) throws -> JSONValue {
        try sorted(JSONValue(encoding: value))
    }

    static func json(reading data: Data) throws -> JSONValue {
        try sorted(JSONValue(parsing: data))
    }

    /// Swift's encoder writes keys in a different order each time. Sorted, equal contents always read the same, so
    /// they have the same version.
    private static func sorted(_ value: JSONValue) -> JSONValue {
        switch value {
        case let .array(items): .array(items.map(sorted))
        case let .object(object):
            .object(JSONObject(object.pairs.sorted { $0.key < $1.key }.map { key, value in
                let names = sets.contains(key) ? value.arrayValue?.compactMap(\.stringValue) : nil
                return (key, names.map { .array($0.sorted().map(JSONValue.string)) } ?? sorted(value))
            }))
        default: value
        }
    }

    func data(_ value: JSONValue) -> Data {
        switch self {
        case .blockout, .scriptLinks: value.pythonDumpsData(indent: 2)
        default: value.pythonDumpsData()
        }
    }

    /// Throws unless Studio can open the file again. Undo and a merged save both ask before they write.
    func check(_ value: JSONValue) throws {
        let data = data(value), decoder = JSONDecoder()
        switch self {
        case .film: try ProductionProject.checkRecord(data)
        case .scriptLinks: _ = try decoder.decode(ScreenplayLinks.self, from: data)
        case .cut: _ = try decoder.decode(SceneEdit.self, from: data)
        case .blockout: _ = try decoder.decode(ShotsDocument.self, from: data)
        case .cast: _ = try decoder.decode([SceneCastMember].self, from: data)
        case .style: _ = try decoder.decode(ShotStyle.self, from: data)
        case .plan: _ = try decoder.decode(ShotPlan.self, from: data)
        }
    }
}
