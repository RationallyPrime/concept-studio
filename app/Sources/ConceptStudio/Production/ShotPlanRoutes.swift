import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

extension ShotPlan {
    func removalIssue(for slug: String, in scene: PrevisScene) -> String? {
        if let entity = scene.entities.first(where: { $0.referenceAssetSlug == slug }) {
            return "Linked to \(entity.name) across this scene. Clear its Reference asset in Blockout first."
        }
        return nil
    }

    @MainActor
    mutating func removeAssignment(
        _ slug: String, from shot: Shot, in store: ShotsStore, project: ProductionProject,
        persist: @escaping (ShotPlan) throws -> Void
    ) throws {
        guard !store.isReadOnly else { throw ShotsEditingError.readOnly }
        guard let scene = store.currentScene, store.currentShot == shot,
              let index = routes.firstIndex(where: { $0.slug == slug }) else {
            throw ShotsEditingError.missing("shot assignment")
        }
        var change = AssignmentRemoval(
            folder: project.directory, sceneID: scene.id, shotID: shot.id, route: routes[index], index: index,
            bound: shot.referenceAssetSlugs.contains(slug)
        )
        let updated = try change.apply(to: self, in: project, scene: scene, shot: shot, undo: false)
        change.dependents = routes.enumerated().filter { _, route in
            route.slug != slug && !updated.routes.contains { $0.slug == route.slug }
        }.map { ($0.offset, $0.element) }
        let remaining = shot.referenceAssetSlugs.filter { $0 != slug }
        let prepared = change.prepared(before: self, after: updated, undo: false)
        try store.perform(
            .setShotReferenceAssets(shot.id, remaining),
            beforeCommit: { try persist(prepared) }, restorePlan: change.restore
        )
        self = updated
    }

    static func checkpoints(in adapter: URL, model: ShotRenderModel = .h3) -> [String: [String]] {
        let access = adapter.startAccessingSecurityScopedResource()
        defer { if access { adapter.stopAccessingSecurityScopedResource() } }
        var choices: [String: [String]] = [:]
        for run in ProjectTrainingRecord.load(from: adapter).runs where run.modelRow()?.id == model.rawValue {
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

/// Keep the exact selection with the Shots edit. Other changes to the shot plan survive undo and redo.
private struct AssignmentRemoval {
    let folder: URL
    let sceneID: SceneID
    let shotID: ShotID
    let route: ShotRoute
    let index: Int
    let bound: Bool
    /// Outfits that left with whoever wore them, with their own settings.
    var dependents: [(index: Int, route: ShotRoute)] = []

    /// Save the exact route in its original position before touching shots.json. Either value of
    /// the shot's asset list now gives a complete plan, even if the second write never happens.
    /// A plan-only assignment has no corresponding shot edit and needs just one write.
    func prepared(before: ShotPlan, after: ShotPlan, undo: Bool) -> ShotPlan {
        guard bound else { return after }
        var result = undo ? after : before
        result.routeIfAssigned = route.slug
        return result
    }

    func restore(_ document: ShotsDocument, undo: Bool) throws {
        guard let scene = document.scenes.first(where: { $0.id == sceneID }),
              let shot = scene.shots.first(where: { $0.id == shotID }) else {
            throw ShotsEditingError.missing("shot")
        }
        let project = try ProductionProject.open(at: folder)
        try project.requireWritableScene(sceneID)
        let plan = try project.plan(sceneID: sceneID, shot: shot, scene: scene)
        let changed = try apply(to: plan, in: project, scene: scene, shot: shot, undo: undo)
        try project.savePlan(prepared(before: plan, after: changed, undo: undo), sceneID: sceneID, shotID: shotID)
    }

    func apply(
        to plan: ShotPlan, in project: ProductionProject, scene: PrevisScene, shot: Shot, undo: Bool
    ) throws -> ShotPlan {
        var updated = plan
        if undo {
            guard !plan.routes.contains(where: { $0.slug == route.slug }) else {
                throw StudioError.message("This asset is already in the shot. Review Cast & References.")
            }
            if let wearer = route.wornBy, plan.outfit(wornBy: wearer) != nil {
                throw StudioError.message("Set Wears to None before restoring the previous outfit.")
            }
            let returning = dependents.filter { item in !plan.routes.contains { $0.slug == item.route.slug } }
            for item in (returning + [(index, route)]).sorted(by: { $0.index < $1.index }) {
                updated.routes.insert(item.route, at: min(item.index, updated.routes.count))
            }
        } else {
            if let issue = project.removalIssue(for: route, plan: plan, in: scene) { throw StudioError.message(issue) }
            guard let current = plan.routes.firstIndex(of: route) else {
                throw StudioError.message("This assignment changed. Review Cast & References before removing it.")
            }
            updated.routes.remove(at: current)
        }
        var next = shot
        next.referenceAssetSlugs.removeAll { $0 == route.slug }
        if undo, bound { next.referenceAssetSlugs.append(route.slug) }
        project.dress(&updated, for: next, in: scene)
        let tags = ShotPromptCompiler.nativeTags(in: plan.shotText(for: shot))
        if route.method == .refpack, !tags.isEmpty {
            let before = try project.renderContext(scene: scene, shot: shot, plan: plan).references
            let after = try project.renderContext(scene: scene, shot: shot, plan: updated).references
            for tag in tags {
                func owner(in map: ShotReferenceMap?) -> (String?, Int?) {
                    let group = map?.groups.first { $0.subjectTag == tag || $0.tags.contains(tag) }
                    return (group?.slug, group?.tags.firstIndex(of: tag))
                }
                if owner(in: before) != owner(in: after) {
                    throw StudioError.message(
                        "This change would reassign or remove \(tag). Edit that tag in the shot first."
                    )
                }
            }
        }
        return updated
    }
}

extension ProductionProject {
    func removalIssue(for route: ShotRoute, plan: ShotPlan, in scene: PrevisScene) -> String? {
        if let issue = plan.removalIssue(for: route.slug, in: scene) { return issue }
        if let person = wearer(of: route) {
            return "\(person.title) wears this. Change what they wear in Cast & World, or use another appearance."
        }
        // An outfit put on in the shot itself, before appearances said what is worn.
        if plan.outfit(wornBy: route.slug) != nil, assets.first(where: { $0.slug == route.slug })?.wears == nil {
            return "Remove the outfit before removing this character."
        }
        return nil
    }

    func refPackBuilds(slug: String) -> [ReferenceAssetRecord] {
        ReferenceAssetCatalog.builds(in: ReferenceAssetCatalog.folder(inProject: directory)).filter {
            $0.slug == slug && $0.hasRefPack && $0.receipt.modelFamily == "minimax-h3"
        }
    }

    func defaultRoute(for slug: String, model: ShotRenderModel = .h3) -> ShotRoute {
        if model == .ltx25 {
            if let asset = assets.first(where: { $0.slug == slug }),
               let adapter = asset.hubAdapters.last(where: { $0.isCompatible(with: .ltx25) }) {
                return ShotRoute(slug: slug, method: .adapter, importedAdapterID: adapter.id)
            }
            return ShotRoute(slug: slug, method: .textOnly)
        }
        if let latest = refPackBuilds(slug: slug).first {
            return ShotRoute(slug: slug, method: .refpack, buildID: latest.buildDirectory.lastPathComponent)
        }
        if let asset = assets.first(where: { $0.slug == slug }) {
            if let adapter = asset.hubAdapters.last(where: { $0.isCompatible(with: .h3) }) {
                return ShotRoute(slug: slug, method: .adapter, importedAdapterID: adapter.id)
            }
            if asset.adapterID != nil { return ShotRoute(slug: slug, method: .adapter) }
        }
        return ShotRoute(slug: slug, method: .refpack)
    }

    struct ResolvedRefPackSelection {
        let records: [ReferenceAssetRecord]
        let entries: [SceneBundleEntryInput]
        let identities: [String]
    }

    /// Single ordered RefPack resolution shared by both preview (`renderContext`) and render (`freezeRoutes`).
    func resolvedRefPackSelection(
        for routes: [ShotRoute],
        verifyDigests: Bool = false,
        visualsOnly: Bool = false
    ) throws -> ResolvedRefPackSelection {
        var records: [ReferenceAssetRecord] = []
        var descriptions: [String: String] = [:]
        var identities: [String] = []
        for route in routes where route.method == .refpack {
            guard let asset = assets.first(where: { $0.slug == route.slug }) else {
                if verifyDigests {
                    throw StudioError.message("Restore \(route.slug) in Cast & World or remove its blocking binding.")
                }
                continue
            }
            let record = try refPackRecord(for: route, asset: asset)
            if visualsOnly, record.artifactURL(for: .refpackVisual) == nil {
                throw StudioError
                    .message("Choose a still RefPack for \(asset.name). Use audio or clips in a video shot.")
            }
            if verifyDigests {
                let kinds: [ShotsMedia.ReferenceAssetArtifact.Kind] = visualsOnly ? [.refpackVisual] : [
                    .refpackVisual,
                    .refpackAudio,
                ]
                for kind in kinds {
                    guard let artifact = record.artifact(for: kind),
                          let url = record.artifactURL(for: kind),
                          !artifact.sha256.isEmpty else { continue }
                    let actual = try RunArtifacts.sha256(of: url)
                    guard actual == artifact.sha256.lowercased() else {
                        throw StudioError.message("Restore the original RefPack bytes for \(asset.name).")
                    }
                }
            }
            records.append(record)
            descriptions[asset.slug] = asset.description
            identities.append("\(asset.id)/\(record.buildDirectory.lastPathComponent)")
        }
        let entries = ReferenceAssetSafetensors.bundleInputs(for: records, descriptions: descriptions)
            .filter { !visualsOnly || $0.role != .audio }
        return ResolvedRefPackSelection(records: records, entries: entries, identities: identities)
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
        var publishedRepo: String?
        var imported: HubArtifactOrigin?
    }

    func routeIssues(scene: PrevisScene, shot: Shot, plan: ShotPlan, adapterFolder: (UUID) throws -> URL) -> [String] {
        castIssues(scene: scene, shot: shot, plan: plan, adapterFolder: adapterFolder)
            + [plan.keyframeIssue(for: shot)].compactMap(\.self)
    }

    func castIssues(scene: PrevisScene, shot: Shot, plan: ShotPlan, adapterFolder: (UUID) throws -> URL) -> [String] {
        var issues: [String] = []
        let bound = Set(scene.entities.compactMap(\.referenceAssetSlug) + shot.referenceAssetSlugs)
        for missing in bound.subtracting(plan.routes.map(\.slug)).sorted() {
            issues.append("Choose a render route for \(missing).")
        }
        issues += plan.routes.compactMap { routeIssue(for: $0, model: shot.model, adapterFolder: adapterFolder) }
        if Set(plan.routes.map(\.slug)).count != plan.routes.count {
            issues.append("Choose one route per participant.")
        }
        issues += sharedOutfitIssues(in: plan.routes)
        if shot.model == .ltx25 { return issues }
        if let prompt = try? plan.renderPrompt(for: shot, sceneRevision: scene.revision),
           let context = try? renderContext(scene: scene, shot: shot, plan: plan) {
            issues += ShotPromptCompiler.referenceTagProblems(prompt, referenceMap: context.references)
            let chosen = plan.routes.filter { $0.method == .refpack }.compactMap { route in
                route.videoUse.map { (route.slug, $0) }
            }
            issues += ShotPromptCompiler.videoUseProblems(
                prompt, references: context.references, chosen: Dictionary(chosen) { first, _ in first },
                frameCount: shot.frameCount
            )
        }
        return issues
    }

    /// One outfit reference dresses one person.
    func sharedOutfitIssues(in routes: [ShotRoute]) -> [String] {
        let cast = assets.filter { asset in routes.contains { $0.slug == asset.slug } }
        return cast.filter { $0.role == .outfit }.compactMap { outfit in
            let wearers = cast.filter { $0.wears?.contains(outfit.slug) == true }
            guard wearers.count > 1 else { return nil }
            return wearers.map(\.name).formatted(.list(type: .and)) + " both wear \(outfit.title). "
                + "Give one of them another outfit in Cast & World."
        }
    }

    func routeIssue(
        for route: ShotRoute,
        model: ShotRenderModel = .h3,
        adapterFolder: (UUID) throws -> URL
    ) -> String? {
        do {
            _ = try routeSource(route, model: model, adapterFolder: adapterFolder)
            return nil
        } catch { return error.localizedDescription }
    }

    func adapterVariantWarning(
        for route: ShotRoute, takeVariant: H3VideoVariant, adapterFolder: ((UUID) throws -> URL)? = nil
    ) -> String? {
        guard route.method == .adapter,
              let asset = assets.first(where: { $0.slug == route.slug }) else { return nil }
        let variant: H3VideoVariant?
        if let id = route.importedAdapterID {
            variant = asset.hubAdapters.first { $0.id == id }?.h3Variant
        } else if let adapterID = asset.adapterID, let runID = route.runID, route.checkpoint != nil,
                  let url = try? adapterFolder?(adapterID) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let saved = ProjectTrainingRecord.load(from: url).runs.first { $0.runID == runID }
            variant = saved.map { $0.isFitting ? .ref2va : .fl2va }
        } else { return nil }
        guard let variant, variant != takeVariant else { return nil }
        return "This adapter was trained for \(variant.title). This take uses \(takeVariant.title)."
    }

    func routeSource(
        _ route: ShotRoute,
        model: ShotRenderModel = .h3,
        adapterFolder: (UUID) throws -> URL
    ) throws -> RouteSource? {
        guard let asset = assets.first(where: { $0.slug == route.slug }) else {
            throw StudioError.message("Restore \(route.slug) in Cast & World or remove its blocking binding.")
        }
        guard route.strength.isFinite, route.strength >= 0 else {
            throw StudioError.message("Choose a valid adapter strength or a different RefPack for \(asset.name).")
        }
        switch route.method {
        case .textOnly:
            guard model == .ltx25 else {
                throw StudioError.message("Choose an H3 adapter or RefPack for \(asset.name).")
            }
            return nil
        case .adapter:
            return try adapterSource(route, asset: asset, model: model, adapterFolder: adapterFolder)
        case .refpack:
            guard model == .h3 else {
                throw StudioError
                    .message("RefPacks require H3. Choose an LTX-2.5 adapter or Text only for \(asset.name).")
            }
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

    private func adapterSource(
        _ route: ShotRoute, asset: ProductionAsset, model: ShotRenderModel, adapterFolder: (UUID) throws -> URL
    ) throws -> RouteSource {
        if let importedID = route.importedAdapterID {
            guard let adapter = asset.hubAdapters.first(where: { $0.id == importedID }) else {
                if model == .ltx25 {
                    throw StudioError.message(
                        "Restore the selected imported LTX-2.5 adapter for \(asset.name) or use Text only."
                    )
                }
                throw StudioError.message("Restore the selected imported adapter for \(asset.name).")
            }
            guard adapter.isCompatible(with: model) else {
                if model == .ltx25 {
                    throw StudioError.message(
                        "The imported adapter \(adapter.name) is for H3 (\(adapter.variant.title)). "
                            + "Choose an LTX-2.5 adapter or use Text only for \(asset.name)."
                    )
                }
                throw StudioError.message(
                    "The imported adapter \(adapter.name) is for \(adapter.variant.title). "
                        + "Choose an H3 adapter or RefPack for \(asset.name)."
                )
            }
            guard let url = ReferenceAssetPaths.confinedURL(relativePath: adapter.relativePath, in: directory) else {
                if model == .ltx25 {
                    throw StudioError.message(
                        "Restore the selected imported LTX-2.5 adapter for \(asset.name) or use Text only."
                    )
                }
                throw StudioError.message("Restore the selected imported adapter for \(asset.name).")
            }
            return RouteSource(
                url: url, role: "adapter", identity: importedID.uuidString, expectedDigest: adapter.source.sha256,
                imported: adapter.source
            )
        }
        guard let id = asset.adapterID, let runID = route.runID, let weight = route.checkpoint else {
            if model == .ltx25 {
                throw StudioError
                    .message("Select a retrieved LTX-2.5 checkpoint for \(asset.name) or use Text only.")
            }
            throw StudioError.message("Select a retrieved H3 run and checkpoint for \(asset.name).")
        }
        let folder = try adapterFolder(id)
        let access = folder.startAccessingSecurityScopedResource()
        defer { if access { folder.stopAccessingSecurityScopedResource() } }
        guard ShotPlan.checkpoints(in: folder, model: model)[runID]?.contains(weight) == true,
              let url = ReferenceAssetPaths.confinedURL(relativePath: "results/\(runID)/\(weight)", in: folder)
        else {
            if model == .ltx25 {
                throw StudioError
                    .message("Retrieve a checkpoint trained for \(asset.name) on LTX-2.5 or use Text only.")
            }
            throw StudioError.message("Retrieve the selected checkpoint from H3 run \(runID) for \(asset.name).")
        }
        let run = ProjectTrainingRecord.load(from: folder).runs.first { $0.runID == runID }
        let checksum = ([run?.retrievedCheckpoint].compactMap(\.self) + (run?.checkpoints ?? []))
            .first { $0.path == weight }?.sha256
        var source = RouteSource(
            url: url, role: "adapter", identity: "\(id)/\(runID)/\(weight)", expectedDigest: checksum, scope: folder
        )
        if case let .pushed(repo) = run?.result?.state { source.publishedRepo = repo }
        return source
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
    func freezeRoutes(
        _ routes: [ShotRoute],
        model: ShotRenderModel = .h3,
        adapterFolder: (UUID) throws -> URL
    ) throws -> [TakeInput] {
        var inputs: [TakeInput] = []
        for route in routes where route.method == .adapter {
            guard let source = try routeSource(route, model: model, adapterFolder: adapterFolder) else { continue }
            let access = source.scope?.startAccessingSecurityScopedResource() == true
            defer { if access { source.scope?.stopAccessingSecurityScopedResource() } }
            var input = try retainTakeInput(
                source.url,
                role: source.role,
                slot: route.slug,
                sourceID: source.identity,
                strength: route.strength,
                socket: model == .ltx25
                    ? .init(node: "adapter\(inputs.count)", input: "lora_name") : CockpitLoRAValues.rows
            )
            if let expected = source.expectedDigest, !expected.isEmpty {
                guard input.digest == expected.lowercased() else {
                    throw StudioError.message("Restore the original bytes for \(source.identity).")
                }
                input.checkpointVerified = true
            }
            input.publishedRepo = source.publishedRepo
            input.hubSources = source.imported.map { [$0] }
            inputs.append(input)
        }
        if model == .ltx25 { return inputs }
        let selection = try resolvedRefPackSelection(for: routes, verifyDigests: true)
        if !selection.records.isEmpty {
            try inputs.append(freezeRefPacks(selection, socket: .init(node: "192", input: "item_1")).input)
        }
        return inputs
    }

    func freezeRefPacks(
        _ selection: ResolvedRefPackSelection, socket: H3CockpitFieldAddress?
    ) throws -> (input: TakeInput, map: SceneReferenceMap) {
        let bundleName = ReferenceAssetSlug.sanitize(selection.records.map(\.slug).joined(separator: "-"))
        let tempFolder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempFolder) }
        let bundleURL = tempFolder.appendingPathComponent(bundleName + ReferenceAssetPaths.referencesSuffix)
        let frozen = try ReferenceAssetSafetensors.freezeBundle(
            entries: selection.entries, bundleName: bundleName, outputURL: bundleURL
        )
        var input = try retainTakeInput(
            bundleURL,
            role: "refpack",
            slot: bundleName,
            sourceID: selection.identities.joined(separator: ","),
            strength: 1,
            socket: socket
        )
        let digests = Set(frozen.layout.parts.values.map(\.digest))
        let origins = selection.records.flatMap { $0.receipt.hubSources ?? [] }.filter { digests.contains($0.sha256) }
        if !origins.isEmpty { input.hubSources = origins }
        input.bundleLayout = frozen.layout
        input.bundleBytes = try bundleURL.resourceValues(forKeys: [.fileSizeKey]).fileSize
        return (input, frozen.map)
    }
}
