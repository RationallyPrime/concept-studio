import ConceptCore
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
    var base: @MainActor () async throws -> PictureSource? = { nil }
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
            PictureSheet(session: session, purpose: purpose, destination: destination, inputs: item.inputs, keep: keep)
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

extension ShotsStore {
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
