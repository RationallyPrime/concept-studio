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
    func refPackBuilds(slug: String) -> [ReferenceAssetRecord] {
        ReferenceAssetCatalog.builds(in: ReferenceAssetCatalog.folder(inProject: directory)).filter {
            $0.slug == slug && $0.hasRefPack && $0.receipt.modelFamily == "minimax-h3"
        }
    }

    func defaultRoute(for slug: String) -> ShotRoute {
        if let latest = refPackBuilds(slug: slug).first {
            return ShotRoute(slug: slug, method: .refpack, buildID: latest.buildDirectory.lastPathComponent)
        }
        if assets.first(where: { $0.slug == slug })?.adapterID != nil {
            return ShotRoute(slug: slug, method: .adapter)
        }
        return ShotRoute(slug: slug, method: .refpack)
    }

    func refPackDescription(for asset: ProductionAsset, record: ReferenceAssetRecord) -> String {
        let live = asset.description.trimmingCharacters(in: .whitespacesAndNewlines)
        return live.isEmpty ? record.description.trimmingCharacters(in: .whitespacesAndNewlines) : live
    }

    func refPackRecord(for route: ShotRoute, asset: ProductionAsset) throws -> ReferenceAssetRecord {
        guard route.strength == 1 else {
            throw StudioError.message("Select \(asset.name)'s RefPack again to use its native strength.")
        }
        let builds = refPackBuilds(slug: asset.slug)
        if let buildID = route.buildID {
            guard let record = builds.first(where: { $0.buildDirectory.lastPathComponent == buildID }) else {
                throw StudioError.message("Restore the H3 RefPack build \(buildID) for \(asset.name).")
            }
            return record
        }
        guard let latest = builds.first else {
            throw StudioError.message("Build a RefPack for \(asset.name) in Cast & World.")
        }
        return latest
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
        if Set(plan.routes.map(\.slug)).count != plan.routes.count {
            issues.append("Choose one route per participant.")
        }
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
            throw StudioError.message("Choose a valid adapter strength or a different RefPack for \(asset.name).")
        }
        switch route.method {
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
        case .refpack:
            let record = try refPackRecord(for: route, asset: asset)
            let artifactKind: ShotsMedia.ReferenceAssetArtifact.Kind = record.artifactURL(for: .refpackVisual) != nil
                ? .refpackVisual : .refpackAudio
            guard let url = record.artifactURL(for: artifactKind) else {
                throw StudioError.message("Restore the H3 RefPack build for \(asset.name).")
            }
            let buildID = record.buildDirectory.lastPathComponent
            return RouteSource(
                url: url,
                role: "refpack",
                identity: "\(asset.id)/\(buildID)",
                expectedDigest: record.artifact(for: artifactKind)?.sha256
            )
        }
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

    /// Freezes all Adapter checkpoints and auto-bundles all selected RefPack assets into a single
    /// `.references.safetensors` set locally on this Mac with zero GPU cost.
    func freezeRoutes(_ routes: [ShotRoute], adapterFolder: (UUID) throws -> URL) throws -> [TakeInput] {
        var inputs: [TakeInput] = []
        var refPackRecords: [ReferenceAssetRecord] = []
        var refPackDescriptions: [String: String] = [:]
        var refPackIdentities: [String] = []
        for route in routes {
            switch route.method {
            case .adapter:
                guard let source = try routeSource(route, adapterFolder: adapterFolder) else { continue }
                let access = source.scope?.startAccessingSecurityScopedResource() == true
                defer { if access { source.scope?.stopAccessingSecurityScopedResource() } }
                var input = try retainTakeInput(
                    source.url,
                    role: source.role,
                    slot: route.slug,
                    sourceID: source.identity,
                    strength: route.strength,
                    socket: CockpitLoRAValues.rows
                )
                if let expected = source.expectedDigest, !expected.isEmpty {
                    guard input.digest == expected.lowercased() else {
                        throw StudioError.message("Restore the original bytes for \(source.identity).")
                    }
                    input.checkpointVerified = true
                }
                inputs.append(input)
            case .refpack:
                guard let asset = assets.first(where: { $0.slug == route.slug }) else {
                    throw StudioError.message("Restore \(route.slug) in Cast & World or remove its blocking binding.")
                }
                let record = try refPackRecord(for: route, asset: asset)
                let buildID = record.buildDirectory.lastPathComponent
                for kind in [ShotsMedia.ReferenceAssetArtifact.Kind.refpackVisual, .refpackAudio] {
                    guard let artifact = record.artifact(for: kind),
                          let url = record.artifactURL(for: kind) else { continue }
                    if !artifact.sha256.isEmpty {
                        let actual = try RunArtifacts.sha256(of: url)
                        guard actual == artifact.sha256.lowercased() else {
                            throw StudioError.message("Restore the original RefPack bytes for \(asset.name).")
                        }
                    }
                }
                refPackRecords.append(record)
                refPackDescriptions[asset.slug] = refPackDescription(for: asset, record: record)
                refPackIdentities.append("\(asset.id)/\(buildID)")
            }
        }
        if !refPackRecords.isEmpty {
            let entries = ReferenceAssetSafetensors.bundleInputs(
                for: refPackRecords, descriptions: refPackDescriptions
            )
            let bundleName = ReferenceAssetSlug.sanitize(refPackRecords.map(\.slug).joined(separator: "-"))
            let tempFolder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: tempFolder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempFolder) }
            let bundleURL = tempFolder.appendingPathComponent(bundleName + ReferenceAssetPaths.referencesSuffix)
            try ReferenceAssetSafetensors.assembleSceneBundle(
                entries: entries, outputURL: bundleURL, bundleName: bundleName
            )
            let input = try retainTakeInput(
                bundleURL,
                role: "refpack",
                slot: bundleName,
                sourceID: refPackIdentities.joined(separator: ","),
                strength: 1,
                socket: H3CockpitFieldAddress(node: "192", input: "item_1")
            )
            inputs.append(input)
        }
        return inputs
    }
}
