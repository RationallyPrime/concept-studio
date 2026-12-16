import ConceptCore
import CryptoKit
import PrevisCore
import ShotsMedia
import SwiftUI

/// Present the sheet with its inputs in one change so a first edit never opens as a blank generation.
struct PictureStart: Identifiable {
    let id = UUID()
    let inputs: [PictureSource]

    init(_ source: PictureSource? = nil) {
        inputs = source.map { [$0] } ?? []
    }
}

struct PictureAction: View {
    let session: StudioSession
    let purpose: PicturePurpose
    let destination: String
    var title = "Make or edit with AI…"
    /// Width over height of the frame the picture will fill.
    var aspect: Double?
    var base: @MainActor () async throws -> PictureSource? = { nil }
    /// What to check before keeping a result.
    var caution: @MainActor (GeneratedPicture) -> String? = { _ in nil }
    let keep: (GeneratedPicture) throws -> Void
    @State private var start: PictureStart?
    @State private var loading = false
    var body: some View {
        Button(title) {
            loading = true
            Task {
                defer { loading = false }
                do {
                    start = try await PictureStart(base())
                } catch { session.errorMessage = StudioSession.describe(error) }
            }
        }
        .disabled(loading || session.demoMode || session.busy)
        .sheet(item: $start) { item in
            PictureSheet(
                session: session, purpose: purpose, destination: destination, inputs: item.inputs, aspect: aspect,
                caution: caution, keep: keep
            )
        }
    }
}

struct TrainingPictureAction: View {
    let session: StudioSession
    let original: URL?

    var body: some View {
        if let folder = session.project?.directory {
            PictureAction(
                session: session,
                purpose: .training,
                destination: "training set",
                base: { original.map { PictureSource(file: $0) }},
                keep: { try session.keepTrainingPicture($0, in: folder) }
            )
        }
    }
}

extension StudioSession {
    func keepTrainingPicture(_ picture: GeneratedPicture, in folder: URL) throws {
        guard var current = project, current.directory == folder, !busy, !editing else {
            throw StudioError.message("Reopen the training set and finish any pending changes.")
        }
        let id = try current.keepTrainingPicture(picture)
        project = current
        selectedImageID = id
        startImageAnalysis()
    }
}

struct PlatePictureAction: View {
    let session: StudioSession
    let store: ShotsStore
    let shot: Shot
    let directory: URL
    let guide: Bool
    var saved: (LocationPlate) -> Void = { _ in }

    var body: some View {
        PictureAction(
            session: session,
            purpose: .plate,
            destination: "location plates",
            title: guide ? "Make plate from blocking…" : "Make or edit with AI…",
            aspect: guide ? shot.canvas.aspect : nil,
            base: {
                if guide {
                    let image = try await store.pictureGuide(shot: shot, directory: directory)
                    return try PictureSource(png: MediaEditor.png(image), name: "Composition guide")
                }
                guard let plate = store.currentPlate, let folder = store.plateFolder else { return nil }
                return try PictureSource(file: PlateImages.url(of: plate, in: folder), name: plate.name)
            }, keep: { result in
                guard directory == session.planningDirectory, !store.isReadOnly else {
                    throw StudioError.message("Reopen the original Blockout project.")
                }
                store.selectShot(shot.id)
                guard store.currentShot?.id == shot.id else { throw ShotsEditingError.missing("shot") }
                try result.withFile { file in
                    let id = try store.addPlate(from: file, projectDirectory: directory, receipt: result.receipt)
                    if let plate = store.currentScene?.plates.first(where: { $0.id == id }) { saved(plate) }
                }
            }
        ).disabled(store.isReadOnly)
    }
}

/// What a rehearsal frame shows, without names, timing or anything that happens later in the shot.
private struct VisibleStaging: Encodable {
    struct Entity: Encodable {
        let asset: String
        let position: Vec3
        let heading: Double
        let gait: Gait
        let travelled: Double
        let joints: [Joint: Double]
        let bounds: [Vec3]
        let setPiece: SetPiece?
        let formation: [Vec3]
    }

    struct Plate: Encodable {
        let file: String
        let match: PlateMatch?
    }

    let canvas: ShotCanvas
    let camera: [Double]
    let entities: [Entity]
    /// The photograph behind the actors, and any others its surfaces can be filled in from.
    let plates: [Plate]
    let lighting: LightingPreset

    init(_ frame: SceneFrame, shot: Shot, scene: PrevisScene) {
        var view = frame.camera
        if let plate = frame.plate {
            // With a plate the guide takes the key's shape, as `pictureGuide` draws it.
            canvas = ShotCompositionGuide.canvas(shot: shot, plate: plate)
            view.verticalFOV = ShotCompositionGuide.verticalFOV(
                of: view, sensor: shot.camera.sensor, aspect: canvas.pixelSize.aspect
            )
            let sources = plate.match == nil ? [] : scene.plates.filter { $0.id != plate.id && $0.match != nil }
            plates = ([plate] + sources).map { Plate(file: $0.file, match: $0.match) }
        } else {
            canvas = frame.canvas
            plates = []
        }
        camera = [
            view.position.x, view.position.y, view.position.z, view.pan, view.tilt, view.roll, view.verticalFOV,
        ]
        entities = frame.entities.map {
            Entity(
                asset: $0.assetID, position: $0.position, heading: $0.heading, gait: $0.gait,
                travelled: $0.distanceTravelled, joints: $0.joints, bounds: [$0.bounds.min, $0.bounds.max],
                setPiece: $0.setPiece, formation: $0.formationPoses.flatMap { [$0.bounds.min, $0.bounds.max] }
            )
        }
        lighting = scene.lighting
    }
}

extension ShotsStore {
    /// Identifies what a shot's first or last rehearsal frame shows. Later marks, names and timing do not change it.
    func staging(of shotID: ShotID, last: Bool) -> PictureReceipt.Staging? {
        guard let scene = document.scenes.first(where: { $0.shots.contains { $0.id == shotID } }),
              let shot = scene.shots.first(where: { $0.id == shotID }),
              let evaluator = try? ShotEvaluator(scene: scene, shotID: shotID, catalog: catalog) else { return nil }
        let frame = evaluator.frame(last ? evaluator.frameCount - 1 : 0)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(VisibleStaging(frame, shot: shot, scene: scene)) else { return nil }
        return .init(last: last, digest: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
    }

    /// Whether a kept picture was made from a rehearsal frame that has since changed.
    func stagingChanged(since staging: PictureReceipt.Staging?, shotID: ShotID) -> Bool {
        guard let staging else { return false }
        return self.staging(of: shotID, last: staging.last) != staging
    }

    func pictureGuide(shot: Shot, directory: URL, last: Bool = false) async throws -> CGImage {
        guard let scene = document.scenes.first(where: { $0.shots.contains(where: { $0.id == shot.id }) }) else {
            throw ShotsEditingError.missing("shot")
        }
        let renderer = try ShotFrameRenderer()
        let evaluator = try ShotEvaluator(scene: scene, shotID: shot.id, catalog: catalog)
        let frame = evaluator.frame(last ? shot.frameCount - 1 : 0)
        let look = PrevisLook(scene: scene)
        if let plate = frame.plate {
            let images = PlateImages(folder: PlateImages.folder(inProject: directory))
            let guide = try await ShotCompositionGuide(
                frame: frame,
                scene: scene,
                shot: shot,
                plate: plate,
                images: images
            )
            return try await guide.image(renderer: renderer, look: look, options: .guide)
        }
        return try await renderer.image(of: frame, look: look)
    }
}

struct CastPictureSheet: View {
    let session: StudioSession
    let project: ProductionProject
    let asset: ProductionAsset
    let inputs: [PictureSource]
    var body: some View {
        PictureSheet(session: session, purpose: .asset(asset.role), destination: asset.name, inputs: inputs) { result in
            guard var current = session.production, current.id == project.id, !session.busy else {
                throw StudioError.message("Return to this production when the current operation finishes.")
            }
            try current.keepPicture(result, for: asset.id)
            session.production = current
        }
    }
}
