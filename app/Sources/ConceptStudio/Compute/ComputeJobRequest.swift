import ConceptCore
import Foundation

enum ComputeJobRequest: Codable, Equatable {
    case reference(ReferenceAssetBuildRequest)
    case upscale(inputs: [UpscaleInput], model: UpscaleModel, target: UpscaleTarget, output: URL)
    case training(dataset: String, output: HubDestination, settings: Data, inputDigest: String?, budget: Double)
    case stills
    case fittingExamPair(FittingExam.ApprovedPairRender)
    case productionTake(sceneID: String, shotID: String)
    case productionFinish(sceneID: String, shotID: String)
    case render(graph: Data, stage: H3CockpitGraph.Stage, external: URL?, profileGPU: String? = nil)
}

extension ComputeJobRequest {
    var isStills: Bool {
        if case .stills = self { true } else { false }
    }

    var productionScene: String? {
        switch self {
        case let .productionTake(sceneID, _), let .productionFinish(sceneID, _): sceneID
        default: nil
        }
    }

    var productionShot: String? {
        switch self {
        case let .productionTake(_, shotID), let .productionFinish(_, shotID): shotID
        default: nil
        }
    }

    func productionAttempt(_ id: UUID, in project: ProductionProject) throws -> TakeRecord {
        switch self {
        case let .productionTake(sceneID, shotID): return try project.take(sceneID: sceneID, shotID: shotID, id: id)
        case let .productionFinish(sceneID, shotID):
            let finish = try project.finish(sceneID: sceneID, id: id)
            guard finish.shotID == shotID else { throw StudioError.message("Restore the original placement receipt.") }
            return finish
        default: throw StudioError.message("Restore the production job request.")
        }
    }

    var inputFiles: [URL] {
        switch self {
        case let .upscale(inputs, _, _, _): inputs.map(\.file)
        case let .reference(request):
            (request.visualInputs + [request.audioInput].compactMap(\.self)).flatMap {
                [$0.fileURL, $0.maskURL, $0.originalURL].compactMap(\.self)
            }
        default: []
        }
    }

    func rebased(from old: URL, into origin: URL, forDispatch: Bool) throws -> Self {
        func relocate(_ file: URL, input: Bool = true) throws -> URL {
            let relative = try Self.relative(file, within: old)
            guard ReferenceAssetPaths.confinedURL(
                relativePath: relative,
                in: origin,
                requireExisting: input && forDispatch
            ) != nil else {
                throw StudioError.message("Restore the job's original file “" + relative + "” before continuing.")
            }
            return origin.appendingPathComponent(relative)
        }
        func relocate(_ input: ReferenceAssetBuildInput) throws -> ReferenceAssetBuildInput {
            try ReferenceAssetBuildInput(
                sampleID: input.sampleID,
                fileURL: relocate(input.fileURL),
                kind: input.kind,
                maskURL: input.maskURL.map { try relocate($0) },
                originalURL: input.originalURL.map { try relocate($0) }
            )
        }
        switch self {
        case let .reference(request):
            return try .reference(ReferenceAssetBuildRequest(
                slug: request.slug,
                name: request.name,
                trigger: request.trigger,
                config: request.config,
                visualInputs: request.visualInputs.map(relocate),
                audioInput: request.audioInput.map(relocate),
                priorAssetDescription: request.priorAssetDescription
            ))
        case let .upscale(inputs, model, target, output):
            return try .upscale(
                inputs: inputs.map { try UpscaleInput(sampleID: $0.sampleID, file: relocate($0.file)) },
                model: model,
                target: target,
                output: relocate(output, input: false)
            )
        default: return self
        }
    }

    static func relative(_ file: URL, within folder: URL) throws -> String {
        guard file.isFileURL else { throw StudioError.message("Use files inside the original job folder.") }
        let prefixes = [folder.standardizedFileURL.path, folder.resolvingSymlinksInPath().standardizedFileURL.path]
        for root in prefixes {
            let prefix = root.hasSuffix("/") ? root : root + "/"
            if file.standardizedFileURL.path.hasPrefix(prefix) {
                return String(file.standardizedFileURL.path.dropFirst(prefix.count))
            }
        }
        throw StudioError.message("A saved job file falls outside its approved destination.")
    }

    func inputDigests(in folder: URL) async throws -> [String: String] {
        let files = Set(inputFiles)
        return try await Task.detached(priority: .userInitiated) {
            var digests: [String: String] = [:]
            for file in files {
                let relative = try Self.relative(file, within: folder)
                guard let path = ReferenceAssetPaths.confinedURL(relativePath: relative, in: folder) else {
                    throw StudioError.message("Restore the original input “" + relative + "”.")
                }
                digests[relative] = try RunArtifacts.sha256(of: path)
            }
            return digests
        }.value
    }
}
