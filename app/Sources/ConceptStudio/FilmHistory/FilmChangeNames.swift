import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

/// What the Undo menu calls each change, worked out from the change itself so that every screen says the same.
extension FilmChange {
    /// How long a pause in typing may be before the next words are a step of their own.
    static let typing: TimeInterval = 5
    /// The same for a slider, a stepper or a drag.
    static let gesture: TimeInterval = 0.8

    init(world old: [ProductionAsset], to new: [ProductionAsset]) {
        let before = Dictionary(old.map { ($0.id, $0) }) { first, _ in first }
        let after = Dictionary(new.map { ($0.id, $0) }) { first, _ in first }
        if let added = new.first(where: { before[$0.id] == nil }) {
            self.init(name: "Add to Cast & World", place: added.place)
        } else if let removed = old.first(where: { after[$0.id] == nil }) {
            self.init(name: "Remove from Cast & World", place: removed.place)
        } else if let asset = new.first(where: { before[$0.id] != $0 }), let was = before[asset.id] {
            self.init(name: asset.changeName(from: was), place: asset.place)
        } else {
            self.init(name: "Change Cast & World", place: FilmPlace(title: "Cast & World"))
        }
    }

    init(plan old: ShotPlan, to new: ShotPlan, shot: ShotID, at place: FilmPlace) throws {
        let changes = try JSONDelta(from: FilmFile.json(old), to: FilmFile.json(new)).changes
        let fields = Set(changes.compactMap { change in
            change.path.first == ".controls" ? change.path.last : change.path.first
        })
        let isTyping = changes.allSatisfy { $0.words != nil } && fields.isSubset(of: Self.written)
            && new.stylePreset == old.stylePreset
        let isNumber = changes.allSatisfy { change in
            (change.before + change.after).allSatisfy { $0.doubleValue != nil }
        }
        let name = switch fields {
        case [".writtenShot"]: "Edit shot text"
        case [".routes"]: "Change cast and references"
        case ["." + ShotPlan.style.fieldID]: "Change style"
        default: "Change shot settings"
        }
        self.init(name: name, place: place)
        if isTyping || isNumber {
            joining = Joining(
                key: "plan \(shot) " + fields.sorted().joined(separator: " "),
                within: isTyping ? Self.typing : Self.gesture
            )
        }
    }

    /// The fields of a shot's plan that someone types in.
    private static let written: Set<String> = Set([".writtenShot"] + ["style", "soundscape", "music", "negative"].map {
        "." + H3CockpitFieldAddress(node: "35", input: $0).fieldID
    })
}

extension ProductionAsset {
    var place: FilmPlace {
        FilmPlace(title: "Cast & World, \(title)", appearance: id)
    }

    fileprivate func changeName(from old: Self) -> String {
        if name != old.name || appearance != old.appearance { return "Rename" }
        if description != old.description { return "Edit description" }
        if pictures != old.pictures { return "Change pictures" }
        if voiceCasting != old.voiceCasting { return "Change voice" }
        if adapterID != old.adapterID || importedAdapters != old.importedAdapters { return "Change adapter" }
        return "Change Cast & World"
    }
}

extension ShotsCommand {
    /// What a person would call it, and the shot it belongs to. Nil when it is the scene's.
    var step: (name: String, shot: ShotID?) {
        switch self {
        case .addScene, .importScenes: ("Add scene", nil)
        case .renameScene: ("Rename scene", nil)
        case .deleteScene: ("Delete scene", nil)
        case .setLighting: ("Change lighting", nil)
        case .replaceScene: ("Block scene", nil)
        case let .addShot(_, id, _, _): ("Add shot", id)
        case let .duplicateShot(_, id): ("Duplicate shot", id)
        case let .restoreShot(_, shot, _, _): ("Add shot", shot.id)
        case let .renameShot(id, _): ("Rename shot", id)
        case let .moveShot(id, _): ("Move shot", id)
        case let .deleteShot(id): ("Delete shot", id)
        case let .setRenderModel(id, _): ("Change render model", id)
        case let .setFrameCount(id, _), let .setEditFrameCount(id, _): ("Change duration", id)
        case let .setCanvas(id, _), let .setKeyCanvas(id, _): ("Change frame size", id)
        case let .setGuideFrames(id, _): ("Change guide frames", id)
        case let .setNotes(id, _): ("Edit shot notes", id)
        case let .setReference(id, _): ("Change reference movie", id)
        case let .setDialogue(id, _): ("Edit dialogue", id)
        case let .setScratchAudio(id, _): ("Change scratch sound", id)
        case let .setPrompt(id, _): ("Change shot draft", id)
        case let .setShotReferenceAssets(id, _): ("Change cast and references", id)
        case let .setShotPlate(id, _): ("Change location picture", id)
        case let .setAsks(id, _): ("Change framing", id)
        case let .giveOwnBlocking(id, _): ("Give shot its own blocking", id)
        case .addPlate, .updatePlate, .deletePlate: ("Change location picture", nil)
        default: staging
        }
    }

    /// The commands that move people, things and the camera.
    private var staging: (name: String, shot: ShotID?) {
        switch self {
        case .addEntity: ("Add to scene", nil)
        case .deleteEntities: ("Remove from scene", nil)
        case .renameEntity, .setLabel: ("Rename", nil)
        case .setPlacement, .setFormation, .setSetPiece: ("Move", nil)
        case .setEntityReferenceAsset: ("Change reference asset", nil)
        case let .setAttachmentHand(_, _, id), let .attach(_, _, id, _): ("Change what is held", id)
        case let .addActorMark(id, _, _), let .updateActorMark(id, _, _): ("Change mark", id)
        case let .deleteMarks(id, _): ("Delete marks", id)
        case let .stageFight(id, _, _, _, _): ("Stage fight", id)
        case let .applyMotion(id, _, _, _), let .overlayMotion(id, _, _): ("Change movement", id)
        case let .applyActionPath(id, _, _, _, _, _): ("Change movement", id)
        case let .setCameraRig(id, _, _, _), let .setTracking(id, _), let .setMount(id, _): ("Change camera", id)
        case let .addCameraMark(id, _), let .updateCameraMark(id, _): ("Move camera", id)
        case let .applyCameraMove(id, _, _), let .applyFraming(id, _, _, _): ("Move camera", id)
        default: ("Change Blockout", nil)
        }
    }
}
