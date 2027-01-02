import Foundation

/// What is picked on a film's screens that only its views would otherwise know.
struct ShownSelection {
    /// The character, location, artifact or material in Cast & World.
    var cast: UUID?
    /// The take on a shot's Takes step.
    var take: UUID?
    /// The selected part of the cut in Edit.
    var placement: UUID?

    // What a search result asks a page to show. The page takes it once.
    var takeToShow: TakeToShow?
    var castToShow: UUID?
    var captionToShow: String?
}

struct TakeToShow: Equatable {
    let scene: String
    let shot: String
    let take: UUID
}

/// What the director has in front of them, by address.
struct SelectionReport: Codable, Equatable {
    /// Nil when Studio didn't answer.
    var filmOpenInStudio: Bool? = true
    var note: String?
    var screen: String?
    var scene: String?
    var shot: String?
    var step: String?
    var take: String?
    var placement: String?
    var world: String?
    var passages: [String]?
}

extension StudioSession {
    var castSelection: UUID? {
        get { shown.cast }
        set { shown.cast = newValue }
    }

    /// Only whether the film is open, when it isn't the one on screen.
    func selectionReport(for film: String) -> SelectionReport {
        guard let production = try? requireOpenFilm(film) else { return SelectionReport(filmOpenInStudio: false) }
        var report = SelectionReport()
        switch workspace {
        case .production: report.screen = "Film home"
        case .castWorld:
            report.screen = "Cast & World"
            report.world = production.assets.first { $0.id == shown.cast }
                .map { FilmAddress.worldItem($0.id).address }
        case .screenplay:
            report.screen = "Screenplay"
            if let selection = screenplay.selection, let passages = screenplay.screenplay?.script.passages {
                report.passages = selection.filter(passages.indices.contains)
                    .map { FilmAddress.passage(passages[$0].id).address }
            }
        case let .sceneShots(_, scene):
            report.screen = editingBlockout ? "Blockout" : "Shot"
            report.scene = FilmAddress.scene(scene).address
            if let shot = sceneShots?.currentShot?.id {
                report.shot = FilmAddress.shot(scene, shot).address
                if !editingBlockout {
                    report.step = shotStep.title
                    if shotStep == .takes, let take = shown.take, isTake(take, of: shot, in: scene) {
                        report.take = FilmAddress.take(scene, shot, take).address
                    }
                }
            }
        case let .sceneEdit(_, scene):
            report.screen = "Edit"
            report.scene = FilmAddress.scene(scene).address
            if let placed = (try? production.edit(for: scene))?.placements
                .first(where: { $0.placementID == shown.placement }) {
                report.placement = FilmAddress.placement(scene, placed.placementID).address
                report.shot = FilmAddress.shot(scene, placed.shotID).address
            }
        default: report.screen = "Somewhere outside this film"
        }
        return report
    }

    private func isTake(_ take: UUID, of shot: String, in scene: String) -> Bool {
        (try? production?.takeIDs(sceneID: scene, shotID: shot))?.contains(take) == true
    }
}
