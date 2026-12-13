import ConceptCore
import Foundation

/// Frozen before the user accepts a specific transfer. Only the larger inputs need private storage.
struct ServerlessPost: Equatable {
    struct Media: Equatable {
        let input: TakeInput
        let file: RefPackPublishing.File
        var onHub: Bool
    }

    let takeID: UUID
    let media: [Media]
    let destination: RepoID?

    init(take: TakeRecord, project: ProductionProject, owner: @MainActor () async throws -> String?) async throws {
        guard take.isServerlessPost, take.finish?.upstreamFinishID == nil, !take.inputs.isEmpty else {
            throw StudioError.message("Choose one repair or finishing pass for this request.")
        }
        var rows = try take.inputs.map { input -> Media in
            guard let socket = input.socket, H3CockpitGraph.value(at: socket, in: take.request.graph) != nil,
                  let url = ReferenceAssetPaths.confinedURL(relativePath: input.retainedPath, in: project.directory),
                  let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0,
                  try RunArtifacts.sha256(of: url) == input.digest else {
                throw StudioError.message("Restore \(input.slot) before sending it to the worker.")
            }
            let ext = url.pathExtension.lowercased()
            let allowed: [String] = switch input.role {
            case "source", "placement": ["mp4", "mov"]
            case "dialogue": ["wav"]
            case "mask": ["png"]
            default: []
            }
            guard allowed.contains(ext) else { throw StudioError.message("Check the format of \(input.slot).") }
            let file = RefPackPublishing.File(
                url: url, path: input.digest + "." + ext, sha256: input.digest, bytes: size
            )
            return Media(input: input, file: file, onHub: false)
        }
        // Charge base64 against the whole envelope, leaving room for the pinned URLs, digests and queue policy.
        var remaining = RunPodServerless.maxRequestBytes - JSONValue.object(take.request.graph).pythonDumpsData().count
            - 16 * 1024
        guard remaining > 0 else { throw StudioError.message("Shorten the repair prompt to fit the render queue.") }
        for index in rows.indices.sorted(by: { rows[$0].file.bytes < rows[$1].file.bytes }) {
            let encoded = (rows[index].file.bytes + 2) / 3 * 4
            if encoded > remaining { rows[index].onHub = true } else { remaining -= encoded }
        }
        if rows.contains(where: \.onHub) {
            guard let owner = try await owner(), !owner.isEmpty else {
                throw StudioError
                    .message("Sign in to Hugging Face in Settings to stage large movies in a private dataset.")
            }
            destination = try RepoID("\(owner)/conceptstudio-takes")
        } else {
            destination = nil
        }
        takeID = take.id
        media = rows
    }

    @MainActor func pin(hub: RenderHub, client: () throws -> HubClient) async throws -> [String: RenderHubFile] {
        guard let destination else { return [:] }
        let files = media.filter(\.onHub).map(\.file)
        let origins = try await RefPackPublishing.publishFiles(
            files, repo: destination, client: client(), message: "Stage frozen movie inputs from Concept Studio"
        )
        do {
            let pins = try await hub.resolve(Set(files.map(\.sha256)), repositories: [], origins: origins)
            guard files.allSatisfy({ pins[$0.sha256]?.bytes == $0.bytes }) else {
                throw StudioError.message("A pinned movie has the wrong size.")
            }
            return pins
        } catch {
            throw StudioError.message(
                "The media is in \(destination.id). Check the worker’s read access to that private dataset. "
                    + "Nothing was rented. " + error.localizedDescription
            )
        }
    }
}

extension TakeRecord {
    var isServerlessPost: Bool {
        repair != nil || finish != nil
    }

    var serverlessVariant: H3VideoVariant {
        get throws {
            guard request.renderModel != .ltx25 else {
                throw StudioError.message("Serverless uses H3. Use a pod with LTX-2.5 weights for this take.")
            }
            // The repair graph binds the bundled image-to-video transformer. Finishes need only its shared toolkit.
            if isServerlessPost { return .fl2va }
            return try H3VideoVariant(graph: request.graph)
        }
    }

    var serverlessFileExtension: String {
        isServerlessPost ? "mov" : "mp4"
    }

    mutating func prepareHubPost(_ plan: ServerlessPost, pins: [String: RenderHubFile]) throws -> JSONObject {
        guard plan.takeID == id, inputs == plan.media.map(\.input) else {
            throw StudioError.message("The selected repair or finish changed. Review its inputs again.")
        }
        var draft = H3CockpitGraph.Draft(request.graph)
        var assets = JSONObject()
        for (index, row) in plan.media.enumerated() {
            let file = row.file
            guard let socket = row.input.socket else { throw StudioError.message("Restore the frozen input socket.") }
            if row.onHub {
                guard let pin = pins[file.sha256], pin.sha256 == file.sha256, pin.bytes == file.bytes else {
                    throw StudioError.message("Check the private upload for \(row.input.slot).")
                }
                assets[file.path] = pin.value
            } else {
                guard try RunArtifacts.sha256(of: file.url) == file.sha256 else {
                    throw StudioError.message("Restore the reviewed \(row.input.slot).")
                }
                assets[file.path] = try .object([
                    "sha256": .string(file.sha256), "data": .string(Data(contentsOf: file.url).base64EncodedString()),
                ])
            }
            draft.set(socket, .string(file.path))
            inputs[index].stagedName = file.path
        }
        request.graph = draft.nodes
        execution.hubFiles = pins
        return ["graph": .object(draft.nodes), "assets": .object(assets)]
    }
}

extension ServerlessPost {
    struct Price: Codable, Equatable {
        let hourlyRate: Double
        let seconds: TimeInterval
        let account: String
        var budget: Double {
            hourlyRate * seconds / 3600
        }
    }

    struct Approval {
        let plan: ServerlessPost
        let price: Price

        func verify(
            _ take: TakeRecord, owner: String?, account: String, rate: Double,
            project: ProductionProject, sceneID: String
        ) throws {
            guard plan.takeID == take.id, plan.media.map(\.input) == take.inputs,
                  price.account == account, price.hourlyRate == rate, price.seconds == H3VideoVariant.timeout,
                  plan.destination == nil || plan.destination?.namespace == owner else {
                throw StudioError.message("Review the current files, accounts and serverless price again.")
            }
            if let finish = take.finish {
                try project.requireChosenTake(finish.sourceTakeID, shotID: take.shotID, sceneID: sceneID)
                if let id = finish.placementID {
                    let edit = try project.edit(for: sceneID)
                    let parent = try project.take(sceneID: sceneID, shotID: take.shotID, id: finish.sourceTakeID)
                    guard let frames = parent.playableOutput?.media?.frameCount,
                          let placement = edit.placements.first(where: { $0.placementID == id }),
                          placement.shotID == take.shotID, placement.finish(using: edit.sceneFinish) == finish.settings,
                          (placement.inFrame ?? 0) == finish.trim.lowerBound,
                          (placement.outFrameExclusive ?? frames) == finish.trim.upperBound else {
                        throw StudioError.message("The cut changed. Review the placement again.")
                    }
                }
            }
        }
    }
}
