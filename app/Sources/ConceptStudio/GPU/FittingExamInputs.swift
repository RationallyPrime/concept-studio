import ConceptCore
import Foundation

extension FittingExam {
    /// Only these two references and the verified checkpoint can leave the Mac. The judging photo
    /// never enters this list. Keep the approved image order even for two identical file extensions.
    struct Inputs {
        let pictures: [RefPackPublishing.File]
        let adapter: RefPackPublishing.File
        let uploads: [RefPackPublishing.File]

        init(exam: FittingExam, transfer: Transfer, takes: [PlannedTake], in folder: URL) throws {
            guard let run = ProjectTrainingRecord.load(from: folder).runs.first(where: { $0.runID == exam.runID }),
                  let saved = run.localSavedFolder,
                  let checkpoint = ReferenceAssetPaths.confinedURL(
                      relativePath: exam.checkpointPath, in: URL(fileURLWithPath: saved), requireExisting: true
                  ) else {
                throw StudioError.message("Restore the original fitting checkpoint in this project.")
            }
            let verified = try LTXIdentityComparison.resolveVerifiedCheckpoint(
                run: run, relativePath: exam.checkpointPath, modelLabel: "fitting"
            )
            guard verified.sha256 == exam.checkpointDigest else {
                throw StudioError.message("The fitting checkpoint changed. Review the exam again.")
            }
            func file(_ url: URL, digest: String, ext: String) throws -> RefPackPublishing.File {
                guard let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, bytes > 0,
                      digest != transfer.judgingTarget?.sha256 else {
                    throw StudioError.message("Keep the judging photo separate from the original fitting inputs.")
                }
                return .init(url: url, path: digest + "." + ext, sha256: digest, bytes: bytes)
            }
            adapter = try file(checkpoint, digest: verified.sha256, ext: "safetensors")
            pictures = try [transfer.personReference, transfer.secondaryReference].map { reference in
                guard let image = ReferenceAssetPaths.confinedURL(
                          relativePath: reference.relativePath, in: folder, requireExisting: true
                      ), try RunArtifacts.sha256(of: image) == reference.sha256,
                      reference.sha256 != transfer.judgingTarget?.sha256 else {
                    throw StudioError.message("Restore the original person and item pictures before rendering.")
                }
                let ext = image.pathExtension.lowercased()
                if ["png", "jpg", "jpeg", "webp"].contains(ext) {
                    return try file(image, digest: reference.sha256, ext: ext)
                }
                // Comfy's input sockets require a supported still format (e.g. a phone HEIC needs PNG).
                let png = try MediaEditor.orientedPNG(Data(contentsOf: image))
                let digest = FittingExam.sha256Hex(png)
                let output = try exam.storageDirectory(in: folder).appendingPathComponent(digest + ".png")
                try AtomicFile.write(png, to: output)
                return try file(output, digest: digest, ext: "png")
            }
            for take in takes {
                let graph = try take.ref2vaRequest.decodedGraph()
                try H3CockpitGraph.checkStockSampling(in: graph)
                let value = H3CockpitGraph.value(at: CockpitLoRAValues.rows, in: graph)
                let rows = value?.objectValue?["__value__"]?.arrayValue ?? []
                if take.arm == .on {
                    guard rows.count == 1, let row = rows.first?.objectValue,
                          row["strength"]?.doubleValue == exam.adapterStrength,
                          row["clipStrength"]?.doubleValue == exam.adapterStrength else {
                        throw StudioError.message("The saved fitting strength changed. Review the exam again.")
                    }
                }
            }
            let largest = takes.map(\.ref2vaRequest.graphJSON.count).max() ?? 0
            var remaining = ServerlessPost.inlineBudget(reserved: largest)
            guard remaining > 0 else { throw StudioError.message("The exam graph exceeds the queue size limit.") }
            var files = pictures
            if takes.contains(where: { $0.arm == .on }) { files.append(adapter) }
            uploads = files.sorted { $0.bytes < $1.bytes }.filter { item in
                let encoded = (item.bytes + 2) / 3 * 4
                if encoded > remaining { return true }
                remaining -= encoded
                return false
            }
        }

        func payload(for take: PlannedTake, pins: [String: RenderHubFile]) throws -> JSONObject {
            var graph = try H3CockpitGraph.Draft(take.ref2vaRequest.decodedGraph())
            var assets = JSONObject()
            func asset(_ file: RefPackPublishing.File) throws -> JSONValue {
                if let pin = pins[file.sha256] {
                    guard pin.sha256 == file.sha256, pin.bytes == file.bytes else {
                        throw StudioError.message("The staged fitting inputs changed. Review them again.")
                    }
                    return pin.value
                }
                guard !uploads.contains(file) else {
                    throw StudioError.message("Check private access to the uploaded fitting files.")
                }
                let data = try Data(contentsOf: file.url)
                guard data.count == file.bytes, FittingExam.sha256Hex(data) == file.sha256 else {
                    throw StudioError.message("Restore the original fitting inputs.")
                }
                return .object(["data": .string(data.base64EncodedString()), "sha256": .string(file.sha256)])
            }
            for (node, file) in zip(["92", "94"], pictures) {
                graph.set(node, "image", .string(file.path))
                assets[file.path] = try asset(file)
            }
            if take.arm == .on {
                guard take.ref2vaRequest.adapterDigest == adapter.sha256 else {
                    throw StudioError.message("The selected fitting checkpoint changed.")
                }
                assets["conceptstudio/" + adapter.path] = try asset(adapter)
            }
            // Keep experiment labels out of worker output filenames and progress.
            graph.set("15", "run_name", .string("blind-" + UUID().uuidString))
            let validated = try H3CockpitGraph.validatedRender(graph.nodes)
            try H3CockpitGraph.checkStockSampling(in: validated)
            return ["graph": .object(validated), "assets": .object(assets)]
        }
    }
}

extension StudioSession {
    func fittingExamPairReview(
        _ exam: FittingExam, pair: Int, in projectFolder: URL
    ) async throws -> FittingExam.PairRenderReview {
        var review = try exam.renderReview(for: pair, in: projectFolder)
        let (transfer, takes) = try exam.pairTakes(for: pair)
        let remaining = takes.filter { review.approvedTakeCodes.contains($0.blindCode) }
        guard !remaining.isEmpty else { throw StudioError.message("Both outputs are already saved.") }
        let inputs = try await Task.detached(priority: .userInitiated) {
            try FittingExam.Inputs(exam: exam, transfer: transfer, takes: remaining, in: projectFolder)
        }.value
        let provider = try requireServerlessComputeReady()
        let account = gpu.runpodKeyFingerprint
        let route = ServerlessRenderRoute.ref2va
        let client = RunPodServerless(key: provider.key, transport: provider.transport, render: route)
        var destination: String?
        if !inputs.uploads.isEmpty {
            guard let owner = try await huggingFace.loadPublishingProfile() else {
                throw StudioError.message("Sign in to Hugging Face to stage large fitting inputs privately.")
            }
            destination = try RepoID("\(owner)/conceptstudio-takes").id
        }
        let rate = try await client.renderRate()
        try requireServerlessAccount(account)
        review.quote = try .init(
            price: .init(hourlyRate: rate, seconds: route.timeout, account: account),
            image: route.image(), revision: route.revision, destination: destination,
            privateDigests: Set(inputs.uploads.map(\.sha256))
        )
        return review
    }

    func fittingPins(
        for inputs: FittingExam.Inputs, quote: FittingExam.ServerlessQuote, hub: RenderHub
    ) async throws -> [String: RenderHubFile] {
        guard quote.privateDigests == Set(inputs.uploads.map(\.sha256)) else {
            throw StudioError.message("The private transfer changed. Review this pair again.")
        }
        guard !inputs.uploads.isEmpty else { return [:] }
        guard let target = quote.destination, let owner = huggingFace.username,
              target == "\(owner)/conceptstudio-takes" else {
            throw StudioError.message("The Hugging Face account changed. Review the fitting transfer again.")
        }
        message = "Preparing private inputs for the blind exam…"
        let origins = try await RefPackPublishing.publishFiles(
            inputs.uploads, repo: RepoID(target), client: hubClient(), message: "Stage private fitting inputs"
        )
        return try await hub.resolve(quote.privateDigests, repositories: [], origins: origins)
    }
}
