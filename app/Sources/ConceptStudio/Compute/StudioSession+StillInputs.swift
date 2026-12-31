import ConceptCore
import Foundation

extension StudioSession {
    /// Find every RefPack and adapter of a still on Hugging Face. Publish the approved RefPacks and stage
    /// adapters that exist only on this Mac. Nothing is rented yet.
    func pinStillInputs(
        _ batch: inout StillBatch,
        in project: ProductionProject,
        hub: RenderHub,
        repositories: String,
        publication: RefPackPublishing.Review?,
        account: String
    ) async throws -> [String: RenderHubFile] {
        let digests = batch.requiredHubDigests
        guard !digests.isEmpty else { return [:] }
        let inputs = [batch.input].compactMap(\.self) + (batch.adapters ?? [])
        let repos = repositories.split(whereSeparator: { $0.isWhitespace || $0 == "," }).map(String.init)
        let known = repos + inputs.compactMap(\.publishedRepo)
        var origins = inputs.flatMap { $0.hubSources ?? [] }
        origins += project.refPackOrigins(holding: digests.subtracting(origins.map(\.sha256)))
        // An adapter that exists only on this Mac waits for its own approval below.
        let local = Set(batch.localAdapters.map(\.digest)).subtracting(batch.requiredRefPackDigests)
        var uploaded: String?
        var pins: [String: RenderHubFile]
        do {
            pins = try await hub.resolve(digests, repositories: known, origins: origins, allowMissing: true)
            let missing = batch.requiredRefPackDigests.subtracting(pins.keys)
            let packs = missing.isEmpty ? [] : project.refPacksPendingPublication(for: batch.routes, matching: missing)
            let added = packs.isEmpty ? [] : try await publishRefPacks(packs, approved: publication)
            if let destination = added.first?.repo {
                let names = packs.map(\.record.name).joined(separator: ", ")
                uploaded = "\(names) \(packs.count == 1 ? "was" : "were") uploaded to your private repo \(destination) "
                    + "and \(packs.count == 1 ? "stays" : "stay") there."
                origins += added
                let existing = batch.input?.hubSources ?? []
                batch.input?.hubSources = existing + added
            }
            let needed = digests.subtracting(local).subtracting(pins.keys)
            if !needed.isEmpty {
                try await pins.merge(hub.resolve(needed, repositories: known, origins: origins)) { first, _ in first }
            }
        } catch let blocked as RenderHubUnreadable {
            guard let uploaded else {
                throw StudioError.message("\(blocked.localizedDescription) Nothing was uploaded or rented.")
            }
            throw StudioError.message(
                "\(uploaded) \(blocked.localizedDescription) Nothing uploads twice, and nothing was rented."
            )
        }
        let files = try batch.adapterFiles(missing: local.subtracting(pins.keys), in: project.directory)
        if !files.isEmpty {
            let owners = batch.localAdapters
            let staged = try await stagePrivately(files, hub: hub, account: account) { file in
                let slug = owners.first { $0.digest == file.sha256 }?.slot
                return project.assets.first { $0.slug == slug }.map { "\($0.name)’s adapter" } ?? file.path
            }
            pins.merge(staged) { first, _ in first }
        }
        try batch.recordAdapterOrigins(pins)
        return pins
    }
}
