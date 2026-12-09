import Foundation
import PrevisCore
import ShotsMedia

extension ShotPlan {
    static func checkpoints(in adapter: URL) -> [String: [String]] {
        let access = adapter.startAccessingSecurityScopedResource()
        defer { if access { adapter.stopAccessingSecurityScopedResource() } }
        var choices: [String: [String]] = [:]
        for run in ProjectTrainingRecord.load(from: adapter).runs where run.modelRow()?.id == "minimax-h3" {
            guard let path = run.localSavedFolder else { continue }
            let root = URL(fileURLWithPath: path)
            guard let files = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
            ) else { continue }
            let weights = files.compactMap { item -> String? in
                guard let file = item as? URL, file.pathExtension == "safetensors",
                      let relative = try? ComputeJobRequest.relative(file, within: root),
                      ReferenceAssetPaths.confinedURL(relativePath: relative, in: root) != nil,
                      (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
                return relative
            }.sorted()
            if !weights.isEmpty { choices[run.runID] = weights }
        }
        return choices
    }
}

extension ProductionProject {
    func referenceBuilds(slug: String) -> [ReferenceAssetRecord] {
        ReferenceAssetCatalog.builds(in: ReferenceAssetCatalog.folder(inProject: directory)).filter {
            $0.slug == slug && $0.hasRefMod && $0.receipt.modelFamily == "minimax-h3"
        }
    }

    func referenceSets() -> [ReferenceBundleRecord] {
        ReferenceAssetCatalog.scanBundles(in: ReferenceAssetCatalog.folder(inProject: directory)).filter {
            ["h3", "h3_video"].contains($0.target ?? "") && !$0.groups.isEmpty
        }
    }

    func referenceSet(at path: String) throws -> ReferenceBundleRecord {
        guard let file = ReferenceAssetPaths.confinedURL(relativePath: path, in: directory),
              let set = referenceSets()
                  .first(where: { $0.url.standardizedFileURL.path == file.standardizedFileURL.path }) else {
            throw StudioError.message("Restore the H3 RefPack set at " + path + ".")
        }
        return set
    }

    struct RouteSource {
        var url: URL
        var role: String
        var identity: String
        var expectedDigest: String?
        var scope: URL?
    }

    func routeIssues(scene: PrevisScene, shot: Shot, plan: ShotPlan, adapterFolder: (UUID) throws -> URL) -> [String] {
        var issues: [String] = []
        let bound = Set(scene.entities.compactMap(\.referenceAssetSlug) + shot.referenceAssetSlugs)
        for missing in bound.subtracting(plan.routes.map(\.slug)).sorted() {
            issues.append("Choose a render route for \(missing).")
        }
        issues += plan.routes.compactMap { routeIssue(for: $0, adapterFolder: adapterFolder) }
        let pictures = plan.routes.filter { $0.method == .reference && $0.pictureID != nil }
        let builds = plan.routes.filter { $0.method == .reference && $0.buildID != nil }
        if pictures.count > 4 { issues.append("This graph has four picture sockets. Use a build or Text only.") }
        let sets = plan.routes.filter { $0.method == .reference }.compactMap(\.setPath)
        if !pictures.isEmpty, !sets.isEmpty {
            issues.append("Use either plain pictures or a RefPack set. The set numbers its own pictures.")
        }
        if sets.count != Set(sets).count { issues.append("Bind each RefPack set once; it carries all its groups.") }
        if builds.count + sets
            .count > 6 { issues.append("This graph has six built reference slots. Use a picture or Text only.") }
        if Set(builds.map(\.strength)).count > 1 {
            issues.append("These RefMods have different saved strengths. Use a picture for one of them.")
        }
        if Set(plan.routes.map(\.slug)).count != plan.routes
            .count { issues.append("Choose one route per participant.") }
        if let prompt = try? plan.renderPrompt(for: shot, sceneRevision: scene.revision),
           let context = try? renderContext(scene: scene, shot: shot, plan: plan) {
            issues += ShotPromptCompiler.referenceTagProblems(prompt, referenceMap: context.references)
        }
        return issues
    }

    func routeIssue(for route: ShotRoute, adapterFolder: (UUID) throws -> URL) -> String? {
        do {
            _ = try routeSource(route, adapterFolder: adapterFolder)
            return nil
        } catch { return error.localizedDescription }
    }

    func routeSource(_ route: ShotRoute, adapterFolder: (UUID) throws -> URL) throws -> RouteSource? {
        guard let asset = assets.first(where: { $0.slug == route.slug }) else {
            throw StudioError.message("Restore \(route.slug) in Cast & World or remove its blocking binding.")
        }
        guard route.strength.isFinite, route.strength >= 0 else {
            throw StudioError.message("Choose a valid adapter strength or a different reference for \(asset.name).")
        }
        switch route.method {
        case .text:
            guard !route.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw StudioError.message("Describe \(asset.name) for its Text only route.")
            }
            return nil
        case .adapter:
            guard let id = asset.adapterID, let runID = route.runID, let weight = route.checkpoint else {
                throw StudioError.message("Select a retrieved H3 run and checkpoint for \(asset.name).")
            }
            let folder = try adapterFolder(id)
            let access = folder.startAccessingSecurityScopedResource()
            defer { if access { folder.stopAccessingSecurityScopedResource() } }
            guard ShotPlan.checkpoints(in: folder)[runID]?.contains(weight) == true,
                  let url = ReferenceAssetPaths.confinedURL(relativePath: "results/\(runID)/\(weight)", in: folder)
            else {
                throw StudioError.message("Retrieve the selected checkpoint from H3 run \(runID) for \(asset.name).")
            }
            let run = ProjectTrainingRecord.load(from: folder).runs.first { $0.runID == runID }
            let checksum = ([run?.retrievedCheckpoint].compactMap(\.self) + (run?.checkpoints ?? []))
                .first { $0.path == weight }?.sha256
            return RouteSource(
                url: url, role: "adapter", identity: "\(id)/\(runID)/\(weight)", expectedDigest: checksum, scope: folder
            )
        case .reference: return try referenceSource(route, asset: asset)
        }
    }

    private func referenceSource(_ route: ShotRoute, asset: ProductionAsset) throws -> RouteSource {
        if let path = route.setPath {
            guard route.buildID == nil, route.pictureID == nil, route.strength == 1 else {
                throw StudioError.message("Select the RefPack set again to use it on its own.")
            }
            return try RouteSource(
                url: referenceSet(at: path).url,
                role: "refpack",
                identity: "\(asset.id)/\(path)"
            )
        }
        if let buildID = route.buildID, route.pictureID == nil {
            guard (0 ... 1).contains(route.strength) else {
                throw StudioError
                    .message("Choose a picture for \(asset.name). Its saved RefMod strength is out of range.")
            }
            guard let record = referenceBuilds(slug: asset.slug).first(where: {
                $0.buildDirectory.lastPathComponent == buildID
            }), let url = record.artifactURL(for: .refmod) else {
                throw StudioError.message("Restore the H3 RefMod build \(buildID) for \(asset.name).")
            }
            return RouteSource(
                url: url,
                role: "refmod",
                identity: "\(asset.id)/\(buildID)",
                expectedDigest: record.artifact(for: .refmod)?.sha256
            )
        }
        guard route.buildID == nil, let picture = asset.pictures.first(where: { $0.id == route.pictureID }) else {
            throw StudioError.message("Select one reference picture or built RefMod for \(asset.name).")
        }
        if asset.requiresCut, picture.approvedCut == nil {
            throw StudioError.message("Approve a cut without a backdrop for \(asset.name) in Cast & World.")
        }
        guard route.strength == 1
        else { throw StudioError.message("Select the picture again to use its original strength.") }
        return try RouteSource(
            url: picture.source(in: directory),
            role: "reference",
            identity: "\(asset.id)/\(picture.id)"
        )
    }

    func retainTakeInput(
        _ source: URL,
        role: String,
        slot: String,
        sourceID: String?,
        strength: Double? = nil,
        socket: H3CockpitFieldAddress?
    ) throws -> TakeInput {
        let files = FileManager.default
        let digest = try RunArtifacts.sha256(of: source)
        let name = source.lastPathComponent
        let relative = "inputs/\(digest)/\(name)"
        guard let target = ReferenceAssetPaths.confinedURL(
            relativePath: relative,
            in: directory,
            requireExisting: false
        ) else {
            throw StudioError.message("Restore the production inputs folder.")
        }
        if !files.fileExists(atPath: target.path) {
            let folder = target.deletingLastPathComponent()
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            let staging = folder.appendingPathComponent(".\(UUID().uuidString)")
            defer { try? files.removeItem(at: staging) }
            try files.copyItem(at: source, to: staging)
            guard try RunArtifacts.sha256(of: staging) == digest else {
                throw StudioError.message("The input changed while copying \(name). Queue it again.")
            }
            do {
                try files.moveItem(at: staging, to: target)
            } catch let error as CocoaError where error.code == .fileWriteFileExists { /* another batch retained it */ }
        }
        guard try RunArtifacts.sha256(of: target) == digest else {
            throw StudioError.message("Restore the retained input \(name). Its bytes differ from the receipt.")
        }
        return TakeInput(
            role: role,
            slot: slot,
            sourceID: sourceID,
            strength: strength,
            socket: socket,
            digest: digest,
            retainedPath: relative
        )
    }

    func freezeRoutes(_ routes: [ShotRoute], adapterFolder: (UUID) throws -> URL) throws -> [TakeInput] {
        var inputs: [TakeInput] = []
        let sockets = ["92", "94", "96", "98"]
        for route in routes {
            guard let source = try routeSource(route, adapterFolder: adapterFolder) else { continue }
            let access = source.scope?.startAccessingSecurityScopedResource() == true
            defer { if access { source.scope?.stopAccessingSecurityScopedResource() } }
            let socket: H3CockpitFieldAddress
            switch source.role {
            case "adapter": socket = CockpitLoRAValues.rows
            case "refmod", "refpack":
                let index = inputs.count { ["refmod", "refpack"].contains($0.role) } + 1
                socket = H3CockpitFieldAddress(node: "192", input: "item_\(index)")
            default:
                let index = inputs.count { $0.role == "reference" }
                guard sockets.indices.contains(index) else { throw StudioError.message("Use at most four pictures.") }
                socket = H3CockpitFieldAddress(node: sockets[index], input: "image")
            }
            var input = try retainTakeInput(
                source.url,
                role: source.role,
                slot: route.slug,
                sourceID: source.identity,
                strength: route.strength,
                socket: socket
            )
            if let expected = source.expectedDigest, !expected.isEmpty {
                guard input.digest == expected.lowercased() else {
                    throw StudioError.message("Restore the original bytes for \(source.identity).")
                }
                if source.role == "adapter" { input.checkpointVerified = true }
            }
            inputs.append(input)
        }
        return inputs
    }
}
