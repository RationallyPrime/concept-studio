import ConceptCore
import Foundation
import ShotsMedia

/// What a still needs from the adapters trained in Studio, read before freezing leaves the main thread.
struct StillTraining {
    var folders: [UUID: URL] = [:]
    var triggers: [UUID: [String]] = [:]

    func folder(_ id: UUID) throws -> URL {
        guard let folder = folders[id] else {
            throw StudioError.message("Choose the folder for this adapter to link it on this Mac.")
        }
        return folder
    }
}

extension ProductionProject {
    func freezeStillAdapters(_ routes: [ShotRoute], training: StillTraining) throws -> [TakeInput] {
        try routes.filter { $0.method != .refpack }.map { route in
            guard route.method == .adapter else {
                throw StudioError.message("Choose a RefPack or an H3 Image adapter for \(route.slug).")
            }
            guard route.strength <= 100 else {
                throw StudioError.message("Choose an adapter strength from 0 to 100.")
            }
            let input = try freezeAdapter(route, model: .h3Image, socket: nil, adapterFolder: training.folder)
            guard let file = ReferenceAssetPaths.confinedURL(relativePath: input.retainedPath, in: directory) else {
                throw StudioError.message("Restore the production inputs folder.")
            }
            try HubImportedAdapter.checkH3Image(file)
            return input
        }
    }

    private func stillTriggers(_ route: ShotRoute, training: StillTraining) -> [String] {
        guard route.method == .adapter, let asset = assets.first(where: { $0.slug == route.slug }) else { return [] }
        let words = if let id = route.importedAdapterID {
            asset.hubAdapters.filter { $0.id == id }.map(\.trigger)
        } else {
            asset.adapterID.flatMap { training.triggers[$0] } ?? []
        }
        return words.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    /// The words that call up each adapter, or the asset's name when it was trained without any.
    func stillAdapterNames(_ routes: [ShotRoute], training: StillTraining) -> [String: String] {
        var names: [String: String] = [:]
        for route in routes where route.method == .adapter {
            names[route.slug] = stillTriggers(route, training: training).first
                ?? assets.first { $0.slug == route.slug }?.name
        }
        return names
    }

    /// An adapter answers to the words it was trained with. Say who they stand for when the direction doesn't use them.
    func introduceStillAdapters(_ routes: [ShotRoute], training: StillTraining, in prompt: String) -> String {
        var lines: [String] = []
        for route in routes {
            let words = stillTriggers(route, training: training)
            guard !words.isEmpty, !words.contains(where: { prompt.localizedCaseInsensitiveContains($0) }),
                  let name = assets.first(where: { $0.slug == route.slug })?.name else { continue }
            let phrase = words.joined(separator: ", ")
            lines.append(phrase.localizedCaseInsensitiveCompare(name) == .orderedSame
                ? "\(name) is in the picture." : "\(name) is \(phrase).")
        }
        return (lines + [prompt]).joined(separator: "\n")
    }
}

extension StillBatch {
    var packRoutes: [ShotRoute] {
        routes.filter { $0.method == .refpack }
    }

    /// Every file the worker reads from Hugging Face.
    var requiredHubDigests: Set<String> {
        requiredRefPackDigests.union((adapters ?? []).map(\.digest))
    }

    /// Trained here and never published. They travel through the person's private storage.
    var localAdapters: [TakeInput] {
        (adapters ?? []).filter { $0.publishedRepo == nil && ($0.hubSources ?? []).isEmpty }
    }

    /// The same direction, cast, adapters and strengths with new seeds.
    func repeated(in project: ProductionProject) throws -> StillBatch {
        for adapter in localAdapters {
            _ = try adapter.localAdapterFile(in: project.directory)
        }
        _ = try sourceURL(in: project)
        let seed = Int.random(in: 0 ... 2_147_483_643)
        return StillBatch(
            id: UUID(), created: Date(), prompt: prompt, width: width, height: height,
            seeds: seeds.indices.map { seed + $0 }, routes: routes, input: input, adapters: adapters,
            parent: parent, quote: nil
        )
    }

    func adapterFiles(missing: Set<String>, in directory: URL) throws -> [RefPackPublishing.File] {
        var chosen = Set<String>()
        return try localAdapters.filter { missing.contains($0.digest) && chosen.insert($0.digest).inserted }
            .map { try $0.localAdapterFile(in: directory) }
    }

    /// Keep the exact commit of every adapter, so a repeat loads the same bytes from the same place.
    mutating func recordAdapterOrigins(_ files: [String: RenderHubFile]) throws {
        guard var adapters else { return }
        for index in adapters.indices {
            guard let file = files[adapters[index].digest] else {
                throw StudioError.message("Check the Hugging Face copy of the adapter for \(adapters[index].slot).")
            }
            adapters[index].hubSources = try [file.origin()]
        }
        self.adapters = adapters
    }

    mutating func stageAdapters(files: [String: RenderHubFile], assets: inout JSONObject) throws {
        guard var adapters else { return }
        for index in adapters.indices {
            let adapter = adapters[index]
            guard let file = files[adapter.digest], file.sha256 == adapter.digest else {
                throw StudioError.message("Check the Hugging Face copy of the adapter for \(adapter.slot).")
            }
            assets[adapter.stillAdapterName] = file.value
            adapters[index].stagedName = adapter.stillAdapterName
        }
        self.adapters = adapters
    }
}

extension TakeInput {
    var stillAdapterName: String {
        "conceptstudio/\(digest).safetensors"
    }

    func localAdapterFile(in directory: URL) throws -> RefPackPublishing.File {
        guard let url = ReferenceAssetPaths.confinedURL(relativePath: retainedPath, in: directory),
              let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0,
              try RunArtifacts.sha256(of: url) == digest else {
            throw StudioError.message("Restore the original adapter for \(slot) before making a picture.")
        }
        return .init(url: url, path: digest + ".safetensors", sha256: digest, bytes: size)
    }
}

extension RenderHubFile {
    func origin() throws -> HubArtifactOrigin {
        let source = try HubArtifactLocation(url)
        guard let path = source.file, source.revision.wholeMatch(of: /[0-9a-f]{40}/) != nil else {
            throw StudioError.message("Restore the frozen Hugging Face links on the original.")
        }
        return HubArtifactOrigin(
            kind: source.kind, repo: source.repo.id, commit: source.revision, path: path, sha256: sha256
        )
    }
}
