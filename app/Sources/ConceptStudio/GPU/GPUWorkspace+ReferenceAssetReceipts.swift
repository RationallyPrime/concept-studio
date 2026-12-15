import Foundation

extension GPUWorkspace {
    func publishedReferenceBuild(
        at destination: URL, runID: String, slug: String, files: [RunFile]
    ) throws -> ReferenceAssetBuildOutcome {
        let receipt: ReferenceAssetReceipt
        do {
            receipt = try verifiedReferenceReceipt(in: destination, runID: runID, files: files, checkLocalSizes: true)
        } catch {
            throw StudioError.message(
                "Reference asset build \(runID) is already in the project but does not match "
                    + "the cloud GPU's outputs. Move \(destination.lastPathComponent) aside, then check the job again."
            )
        }
        return ReferenceAssetBuildOutcome(
            buildID: runID, slug: slug,
            relativeDirectory: ReferenceAssetPaths.relativeBuildDirectory(slug: slug, buildID: runID),
            outputDirectory: destination, receipt: receipt
        )
    }

    /// Checks the receipt in `folder` against the files the pod reported, and with `checkLocalSizes` that each
    /// artifact on disk has the size the pod reported.
    func verifiedReferenceReceipt(
        in folder: URL, runID: String, files: [RunFile], checkLocalSizes: Bool = false
    ) throws -> ReferenceAssetReceipt {
        let receipt = try JSONDecoder().decode(
            ReferenceAssetReceipt.self, from: Data(contentsOf: folder.appendingPathComponent("receipt.json"))
        )
        guard !receipt.artifacts.isEmpty else {
            throw StudioError.message("Reference asset build \(runID) listed no artifacts.")
        }
        for artifact in receipt.artifacts {
            guard let file = files.first(where: { $0.path == artifact.path }),
                  let url = ReferenceAssetPaths.confinedURL(relativePath: artifact.path, in: folder),
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true else {
                throw StudioError.message("Reference asset build \(runID) is missing \(artifact.path).")
            }
            guard artifact.sizeBytes == 0 || artifact.sizeBytes == file.size,
                  artifact.sha256.isEmpty || artifact.sha256.lowercased() == file.sha256.lowercased(),
                  !checkLocalSizes || values.fileSize == file.size
            else { throw StudioError.message("\(artifact.path) differs from the reference build receipt.") }
        }
        return receipt
    }
}
