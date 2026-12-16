import CoreGraphics
import CoreVideo
import Foundation
import PrevisCore

/// Builds a shot package in the destination's staging folder, validates it there, then delivers it.
@MainActor public final class ShotExporter {
    public let catalog: ContentCatalog
    private var renderer: ShotFrameRenderer?

    public init(catalog: ContentCatalog) throws {
        self.catalog = catalog
    }

    /// Validates before delivering. Cancelling the Task leaves no staged or partial package.
    public func export(
        scene: PrevisScene,
        shotID: ShotID,
        options: ExportOptions,
        to destination: any PackageDestination,
        progress: @escaping @MainActor (ExportProgress) -> Void
    ) async throws -> ExportedPackage {
        let evaluator = try ShotEvaluator(scene: scene, shotID: shotID, catalog: catalog)
        guard let shot = scene.shots.first(where: { $0.id == shotID }) else {
            throw ShotsMediaError("Scene \"\(scene.name)\" has no shot \(shotID).")
        }
        let errors = ShotsValidation.dialogueProblems(for: shot, in: scene).filter { $0.severity == .error }
        guard errors.isEmpty else { throw ShotsError.invalid(errors) }
        let passes = PassKind.allCases.filter(options.passes.contains)
        let plate = shot.plateID.flatMap { id in scene.plates.first { $0.id == id } }
        let plateImages = try plate.map { plate in
            guard let folder = options.plateFolder else {
                throw ShotsMediaError(
                    "Shot \"\(shot.name)\" is blocked over the plate \"\(plate.name)\", and this export wasn't "
                        + "told where the project's plate images are."
                )
            }
            let images = PlateImages(folder: folder)
            _ = try images.image(for: plate)
            return images
        }
        let refCatalog = options.referenceAssetFolder.map { ReferenceAssetCatalog.scan(in: $0) } ?? []
        let resolvedRefs = options.referenceAssetFolder != nil
            ? ReferenceAssetCatalog.resolve(scene: scene, shot: shot, catalog: refCatalog) : nil
        let hasReferenceState = resolvedRefs.map { !$0.isEmpty || !$0.missingSlugs.isEmpty } ?? false
        let referenceMap = hasReferenceState ? resolvedRefs : nil
        let referenceRecords = Dictionary(uniqueKeysWithValues: refCatalog.map { ($0.slug, $0) })
        let staging = try destination.stagingDirectory()
        do {
            if renderer == nil,
               options.renderKeys || plateImages != nil || passes.contains(where: { $0 == .clean || $0 == .matte }) {
                renderer = try ShotFrameRenderer()
            }
            let writer = try PackageWriter(
                scene: scene,
                shot: shot,
                frames: (0 ..< evaluator.frameCount).map { evaluator.frame($0) },
                folder: staging,
                renderer: renderer,
                promptFacts: shot.prompt != nil ? ShotPromptCompiler.facts(
                    scene: scene, shotID: shotID, catalog: catalog, referenceMap: referenceMap
                ) : nil,
                audioDirectory: options.audioDirectory,
                plateImages: plateImages,
                staged: evaluator.staging(),
                warnings: evaluator.warnings().map(\.message),
                referenceMap: referenceMap,
                referenceRecords: referenceRecords,
                progress: progress
            )
            let manifest = try await writer.write(passes: passes, renderKeys: options.renderKeys)
            progress(ExportProgress(step: "Checking the package…", fractionCompleted: 1))
            let problems = await PackageValidator.problems(at: staging)
            // Cancelled while checking, the validator can't read the videos; that is the cancellation, not a fault.
            try Task.checkCancellation()
            guard problems.isEmpty else {
                throw ShotsMediaError("The exported package isn't valid: \(problems.joined(separator: " "))")
            }
            let url = try await destination.deliver(staged: staging, manifest: manifest)
            var package = ExportedPackage(url: url, manifest: manifest)
            package.hasLayoutBoxes = writer.hasLayoutBoxes
            return package
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }
}
