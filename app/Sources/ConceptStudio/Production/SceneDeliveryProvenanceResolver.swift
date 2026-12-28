import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

/// Walks active placements, resolved finishes, parents, previous-shot keys, and traceable F60 take excerpts
/// to consolidate a sanitized `SceneDeliveryProvenance` without exposing private paths or prompts.
struct SceneDeliveryProvenanceResolver {
    struct PlacementSpec {
        let ordinal: Int
        let placement: SceneEdit.Placement
        let shot: Shot?
        let resolved: SceneCut.Placement?
        let shotName: String
        let inFrame: Int
        let outFrame: Int
        let frameCount: Int
        let chosenTakeID: String?
        let sceneFinish: SceneFinish.Settings?
    }

    private struct EngineBucket {
        let id: String
        let displayName: String
        var variants: Set<String> = []
        var revisions: Set<SceneDeliveryProvenance.ModelRevision> = []
        var hasUnrecordedRevision = false
        let licenseID: String?
        let licenseName: String?
        let licenseURL: String?
    }

    fileprivate struct EngineAttribution {
        let id: String?
        let displayName: String
        let variant: String
    }

    fileprivate struct PlacementTrace {
        let ordinal: Int
        let shotName: String
        var ancestors: [SceneDeliveryProvenance.AncestorSummary] = []
        var references: [SceneDeliveryProvenance.ReferenceIdentity] = []
        var adapters: [SceneDeliveryProvenance.AdapterIdentity] = []
        var finishOps: [String] = []
        var unknownReasons: [String] = []
        var visited: Set<UUID> = []
    }

    let project: ProductionProject
    let scene: PrevisScene
    let finishes: [TakeRecord]
    private var engines: [String: EngineBucket] = [:]
    private var digestCache: [String: String] = [:]
    private(set) var unknownEntries: [SceneDeliveryProvenance.UnknownEntry] = []

    init(project: ProductionProject, scene: PrevisScene, finishes: [TakeRecord]) {
        self.project = project
        self.scene = scene
        self.finishes = finishes
    }

    mutating func buildPlacementReport(_ spec: PlacementSpec) -> SceneDeliveryProvenance.PlacementReport {
        var trace = PlacementTrace(ordinal: spec.ordinal, shotName: spec.shotName)
        if let resolved = spec.resolved, resolved.source == nil {
            let reason = resolved.issue ?? "Placement resolves as a gap with no playable media."
            recordUnknown(.missingTake, reason, in: &trace)
            return emptyReport(spec, unknowns: trace.unknownReasons)
        }
        guard let rawID = spec.chosenTakeID, let takeID = UUID(uuidString: rawID) else {
            recordUnknown(.missingTake, "No chosen take recorded for this placement.", in: &trace)
            return emptyReport(spec, unknowns: trace.unknownReasons)
        }
        guard let take = findTake(id: takeID, preferredShotID: spec.shot?.id ?? spec.placement.shotID) else {
            recordUnknown(
                .missingTake,
                "Chosen take receipt is missing or unreadable (\(takeID.uuidString.prefix(8))).",
                in: &trace
            )
            return emptyReport(spec, unknowns: trace.unknownReasons)
        }

        let engine = recordEngine(for: take, in: &trace)
        trace.visited.insert(take.id)
        let appliedFinish = resolveAppliedFinish(for: take, spec: spec, trace: &trace)
        collectAncestorsAndInputs(of: take, trace: &trace)

        let deliveredDigest = appliedFinish?.playableOutput?.digest ?? take.completedMovie?.digest
        return SceneDeliveryProvenance.PlacementReport(
            ordinal: spec.ordinal,
            placementID: spec.placement.placementID,
            shotName: spec.shotName,
            inFrame: spec.inFrame,
            outFrameExclusive: spec.outFrame,
            frameCount: spec.frameCount,
            engineID: engine.id,
            engineName: engine.displayName,
            variant: engine.variant,
            takeOrigin: take.origin,
            outputDigest: deliveredDigest,
            finishOperations: trace.finishOps,
            ancestors: trace.ancestors,
            references: trace.references,
            adapters: trace.adapters,
            unknownReasons: trace.unknownReasons
        )
    }

    func sortedEngines() -> [SceneDeliveryProvenance.EngineSummary] {
        engines.values.sorted { $0.displayName < $1.displayName }.map { bucket in
            let sortedRevisions = bucket.revisions.sorted {
                ($0.repo, $0.variant ?? "", $0.revision) < ($1.repo, $1.variant ?? "", $1.revision)
            }
            return SceneDeliveryProvenance.EngineSummary(
                id: bucket.id,
                displayName: bucket.displayName,
                variants: bucket.variants.sorted(),
                modelRevisions: sortedRevisions,
                hasUnrecordedRevision: bucket.hasUnrecordedRevision,
                licenseID: bucket.licenseID,
                licenseName: bucket.licenseName,
                licenseURL: bucket.licenseURL
            )
        }
    }
}

private extension SceneDeliveryProvenanceResolver {
    var assetByID: [UUID: ProductionAsset] {
        Dictionary(project.assets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    mutating func cachedSHA256(of url: URL) -> String? {
        let key = url.standardizedFileURL.path
        if let cached = digestCache[key] { return cached }
        guard let digest = try? RunArtifacts.sha256(of: url) else { return nil }
        digestCache[key] = digest
        return digest
    }

    mutating func recordUnknown(
        _ category: SceneDeliveryProvenance.UnknownCategory, _ detail: String, in trace: inout PlacementTrace
    ) {
        trace.unknownReasons.append(detail)
        unknownEntries.append(.init(
            placementOrdinal: trace.ordinal, shotName: trace.shotName, category: category, detail: detail
        ))
    }

    func emptyReport(_ spec: PlacementSpec, unknowns: [String]) -> SceneDeliveryProvenance.PlacementReport {
        .init(
            ordinal: spec.ordinal, placementID: spec.placement.placementID, shotName: spec.shotName,
            inFrame: spec.inFrame, outFrameExclusive: spec.outFrame, frameCount: spec.frameCount,
            engineID: nil, engineName: "Unknown", variant: "Unknown", takeOrigin: nil, outputDigest: nil,
            finishOperations: [], ancestors: [], references: [], adapters: [], unknownReasons: unknowns
        )
    }

    mutating func recordEngine(for take: TakeRecord, in trace: inout PlacementTrace) -> EngineAttribution {
        if let finish = take.finish {
            return EngineAttribution(id: nil, displayName: "Post-processing", variant: finish.title)
        }
        if take.repair?.operation == .dialogue {
            return EngineAttribution(id: nil, displayName: "Audio repair", variant: "Repair dialogue line")
        }
        // The parent take carries the model and its terms.
        if take.origin == "sound" || take.recomposition != nil {
            let operation = take.origin == "sound" ? "Sound mix" : "New set"
            return EngineAttribution(id: nil, displayName: "Made on this Mac", variant: operation)
        }
        let model = take.request.renderModel ?? .h3, modelID = model.rawValue
        let row = ModelTable.shared.row(id: modelID)
        let displayName = row?.displayName ?? (model == .ltx25 ? "LTX-2.5" : "MiniMax H3")
        let variant = describeVariant(for: take, model: model)
        var bucket = engines[modelID] ?? EngineBucket(
            id: modelID, displayName: displayName, licenseID: row?.license.id,
            licenseName: row?.license.name, licenseURL: row?.license.url
        )
        bucket.variants.insert(variant)
        if let revisions = take.execution.modelRevisions, !revisions.isEmpty {
            for (repo, rev) in revisions where !rev.isEmpty {
                bucket.revisions.insert(.init(repo: repo, revision: rev, variant: variant))
            }
        } else {
            bucket.hasUnrecordedRevision = true
            recordUnknown(
                .unrecordedModelRevision,
                "Model revision was not recorded for \(displayName) (\(variant)) on take "
                    + "\(take.id.uuidString.prefix(8)).",
                in: &trace
            )
        }
        engines[modelID] = bucket
        return EngineAttribution(id: modelID, displayName: displayName, variant: variant)
    }

    func describeVariant(for take: TakeRecord, model: ShotRenderModel) -> String {
        if model == .ltx25 {
            let hasFirst = take.inputs.contains { $0.role == H3CockpitGraph.Branch.startFrame.rawValue }
            let hasLast = take.inputs.contains { $0.role == H3CockpitGraph.Branch.endFrame.rawValue }
            let hasAdapter = take.inputs.contains { $0.role == "adapter" }
            let mode = if hasFirst, hasLast {
                "First and last frames"
            } else if hasFirst {
                "First frame"
            } else {
                "Text to video"
            }
            return hasAdapter ? "Distilled · \(mode) · Adapter" : "Distilled · \(mode)"
        }
        if take.request.solar != nil { return "Ref2VA · SolarRenderer INT8" }
        if take.request.controls["41.unet_name"] == .string(NativeH3Shot.checkpoint) {
            return ServerlessRenderRoute.nativeH3.title
        }
        if let parsed = try? H3VideoVariant(graph: take.request.graph) { return parsed.title }
        return take.inputs.contains { $0.role == "refpack" } ? H3VideoVariant.ref2va.title : H3VideoVariant.fl2va.title
    }

    /// Matches finishes strictly against `SceneEditResolution.resolveFinish` rules and the resolved cut source URL.
    mutating func resolveAppliedFinish(
        for take: TakeRecord,
        spec: PlacementSpec,
        trace: inout PlacementTrace
    ) -> TakeRecord? {
        guard spec.placement.finishOverride != .source,
              let sourceOutput = take.playableOutput, let sourceMedia = sourceOutput.media else { return nil }
        var matches: [TakeRecord] = []
        if let settings = spec.placement.finish(using: spec.sceneFinish) {
            let expected = SceneFinish(
                placementID: spec.placement.placementID, sourceTakeID: take.id, sourceDigest: sourceOutput.digest,
                trim: spec.inFrame ..< spec.outFrame, settings: settings, media: sourceMedia
            )
            matches = finishes.filter { $0.finish == expected && $0.execution.state == .done }
                .sorted { $0.execution.queuedAt > $1.execution.queuedAt }
        }
        if let whole = take.finishedRecord(in: finishes) { matches.append(whole) }
        let resolvedPath = spec.resolved?.url?.standardizedFileURL.path

        var applied: TakeRecord?
        for attempt in matches {
            guard let output = attempt.playableOutput, let media = output.media, attempt.finish?.accepts(media) == true,
                  let folder = try? project.finishFolder(sceneID: scene.id, id: attempt.id),
                  let url = ReferenceAssetPaths.confinedURL(relativePath: output.relativePath, in: project.directory),
                  url.deletingLastPathComponent().standardizedFileURL.path ==
                  folder.appendingPathComponent("outputs").standardizedFileURL.path,
                  cachedSHA256(of: url) == output.digest else { continue }
            if let resolvedPath, url.standardizedFileURL.path != resolvedPath { continue }
            applied = attempt
            break
        }
        guard let activeFinish = applied, let finish = activeFinish.finish else { return nil }
        trace.finishOps.append(finish.title)
        if let upstreamID = finish.upstreamFinishID {
            if let upstream = finishes.first(where: { $0.id == upstreamID }) {
                if let title = upstream.finish?.title { trace.finishOps.insert(title, at: 0) }
                appendFinishAncestor(upstream, relation: "upstream_finish", into: &trace)
            } else {
                recordUnknown(
                    .missingAncestor,
                    "Missing upstream finish receipt (\(upstreamID.uuidString.prefix(8))).",
                    in: &trace
                )
            }
        }
        return activeFinish
    }

    mutating func collectAncestorsAndInputs(of take: TakeRecord, trace: inout PlacementTrace) {
        if let parentID = take.parentTakeID {
            followTake(
                id: parentID, preferredSceneID: scene.id, preferredShotID: take.shotID,
                relation: "parent", trace: &trace
            )
        }
        for input in take.inputs {
            inspectInput(input, of: take, trace: &trace)
        }
    }

    mutating func inspectInput(_ input: TakeInput, of take: TakeRecord, trace: inout PlacementTrace) {
        let hubs = (input.hubSources ?? []).map(SceneDeliveryProvenance.HubSourceSummary.init)
        let slotLabel = sanitizedSlot(input.slot)
        switch input.role {
        case "adapter":
            let verified = input.checkpointVerified == true || !hubs.isEmpty
            let entry = SceneDeliveryProvenance.AdapterIdentity(
                slot: slotLabel, digest: input.digest, checkpointVerified: verified,
                hubSources: hubs, publishedRepo: input.publishedRepo
            )
            if !trace.adapters.contains(entry) { trace.adapters.append(entry) }
            if !verified, input.publishedRepo == nil {
                recordUnknown(
                    .unverifiedAdapter,
                    "Unverified adapter “\(slotLabel)” (digest \(input.digest.prefix(12))).",
                    in: &trace
                )
            }
        case "refpack":
            inspectRefPackInput(input, slotLabel: slotLabel, hubs: hubs, trace: &trace)
        default:
            inspectMediaInput(input, of: take, slotLabel: slotLabel, hubs: hubs, trace: &trace)
        }
    }

    mutating func inspectRefPackInput(
        _ input: TakeInput,
        slotLabel: String,
        hubs: [SceneDeliveryProvenance.HubSourceSummary],
        trace: inout PlacementTrace
    ) {
        appendReference(
            role: input.role, slot: slotLabel, digest: input.digest, verified: true,
            note: "RefPack reference", hubs: hubs, publishedRepo: input.publishedRepo, into: &trace
        )
        guard let sourceID = input.sourceID, !sourceID.isEmpty else { return }
        for identity in sourceID.split(separator: ",").map(String.init) {
            let parts = identity.split(separator: "/", maxSplits: 1).map(String.init)
            guard parts.count == 2, let assetID = UUID(uuidString: parts[0]) else { continue }
            let buildName = parts[1]
            guard let asset = assetByID[assetID],
                  let build = project.refPackBuilds(slug: asset.slug)
                      .first(where: { $0.buildDirectory.lastPathComponent == buildName }) else {
                recordUnknown(
                    .unverifiedReference,
                    "RefPack build receipt “\(buildName)” is missing; source excerpts cannot be verified.",
                    in: &trace
                )
                continue
            }
            followTraceableBuildExcerpts(build: build, asset: asset, trace: &trace)
        }
    }

    /// Traces ONLY excerpts whose digest matches an actual source recorded in the frozen RefPack build receipt.
    mutating func followTraceableBuildExcerpts(
        build: ReferenceAssetRecord,
        asset: ProductionAsset,
        trace: inout PlacementTrace
    ) {
        let sourceDigests = Set(build.receipt.sources.map { $0.sha256.lowercased() }.filter { !$0.isEmpty })
        guard !sourceDigests.isEmpty else { return }
        if let clip = asset.clip, sourceDigests.contains(clip.sha256.lowercased()) {
            followTake(
                id: clip.excerpt.takeID, preferredSceneID: clip.excerpt.sceneID,
                preferredShotID: clip.excerpt.shotID, relation: "excerpt_from_take", trace: &trace
            )
        }
        for picture in asset.pictures {
            guard let excerpt = picture.excerpt else { continue }
            var candidateURLs: [URL] = []
            if let sourceURL = try? picture.source(in: project.directory) { candidateURLs.append(sourceURL) }
            if let origURL = ReferenceAssetPaths.confinedURL(
                relativePath: picture.original, in: project.directory, requireExisting: true
            ), !candidateURLs.contains(where: { $0.standardizedFileURL.path == origURL.standardizedFileURL.path }) {
                candidateURLs.append(origURL)
            }
            let matched = candidateURLs.contains { url in
                guard let digest = cachedSHA256(of: url)?.lowercased() else { return false }
                return sourceDigests.contains(digest)
            }
            if matched {
                followTake(
                    id: excerpt.takeID, preferredSceneID: excerpt.sceneID,
                    preferredShotID: excerpt.shotID, relation: "excerpt_from_take", trace: &trace
                )
            }
        }
    }

    mutating func inspectMediaInput(
        _ input: TakeInput,
        of take: TakeRecord,
        slotLabel: String,
        hubs: [SceneDeliveryProvenance.HubSourceSummary],
        trace: inout PlacementTrace
    ) {
        if inspectInternalStudioInput(input, of: take, slotLabel: slotLabel, hubs: hubs, trace: &trace) { return }
        if let upstream = parseTakeSourceID(input.sourceID) {
            followTake(
                id: upstream.takeID, preferredSceneID: upstream.sceneID, preferredShotID: upstream.shotID,
                relation: "\(input.role)_from_take", trace: &trace
            )
            appendReference(
                role: input.role, slot: slotLabel, digest: input.digest, verified: true,
                note: "Derived from upstream take", hubs: hubs, publishedRepo: input.publishedRepo, into: &trace
            )
            return
        }
        if let sourceID = input.sourceID, sourceID.contains("/revision-") {
            appendReference(
                role: input.role, slot: slotLabel, digest: input.digest, verified: true,
                note: "Blockout guide", hubs: hubs, publishedRepo: input.publishedRepo, into: &trace
            )
            return
        }
        if let receipt = readPictureReceipt(for: input) {
            appendReference(
                role: input.role, slot: slotLabel, digest: input.digest, verified: true,
                note: "Picture generation (\(receipt.recipe.model.title))", hubs: hubs,
                publishedRepo: input.publishedRepo, into: &trace
            )
            return
        }
        if let excerpt = matchingTakeExcerpt(for: input) {
            followTake(
                id: excerpt.takeID, preferredSceneID: excerpt.sceneID, preferredShotID: excerpt.shotID,
                relation: "excerpt_from_take", trace: &trace
            )
            appendReference(
                role: input.role, slot: slotLabel, digest: input.digest, verified: true,
                note: "Saved take excerpt (\(excerpt.kind.rawValue))", hubs: hubs,
                publishedRepo: input.publishedRepo, into: &trace
            )
            return
        }
        if input.role == "plate", let plateID = input.sourceID,
           scene.plates.contains(where: { $0.id == plateID }) {
            appendReference(
                role: input.role, slot: slotLabel, digest: input.digest, verified: true,
                note: "Scene plate", hubs: hubs, publishedRepo: input.publishedRepo, into: &trace
            )
            return
        }
        if !hubs.isEmpty || input.publishedRepo != nil {
            appendReference(
                role: input.role, slot: slotLabel, digest: input.digest, verified: true,
                note: "Hub reference", hubs: hubs, publishedRepo: input.publishedRepo, into: &trace
            )
            return
        }
        appendReference(
            role: input.role, slot: slotLabel, digest: input.digest, verified: false,
            note: "Unverifiable imported media", hubs: [], publishedRepo: nil, into: &trace
        )
        recordUnknown(
            .unverifiableMedia,
            "Unverifiable imported media in \(input.role) “\(slotLabel)” (digest \(input.digest.prefix(12))).",
            in: &trace
        )
    }

    mutating func inspectInternalStudioInput(
        _ input: TakeInput,
        of take: TakeRecord,
        slotLabel: String,
        hubs: [SceneDeliveryProvenance.HubSourceSummary],
        trace: inout PlacementTrace
    ) -> Bool {
        if input.role == "source", let parentUUID = input.sourceID.flatMap(UUID.init(uuidString:)) {
            followTake(
                id: parentUUID, preferredSceneID: scene.id, preferredShotID: take.shotID,
                relation: "repair_source", trace: &trace
            )
            appendReference(
                role: input.role, slot: slotLabel, digest: input.digest, verified: true,
                note: "Parent take movie", hubs: hubs, publishedRepo: input.publishedRepo, into: &trace
            )
            return true
        }
        if input.role == "latent", take.parentTakeID != nil || take.isRefinement {
            appendReference(
                role: input.role, slot: slotLabel, digest: input.digest, verified: true,
                note: "Retained parent latent and guides", hubs: hubs, publishedRepo: input.publishedRepo, into: &trace
            )
            return true
        }
        if input.role == "mask", take.repair?.operation == .region || take.recomposition != nil {
            appendReference(
                role: input.role, slot: slotLabel, digest: input.digest, verified: true,
                note: take.recomposition == nil ? "Repair region mask" : "Approved performance mask", hubs: hubs,
                publishedRepo: input.publishedRepo, into: &trace
            )
            return true
        }
        if input.role == "placement", take.finish != nil {
            appendReference(
                role: input.role, slot: slotLabel, digest: input.digest, verified: true,
                note: "Placement source movie", hubs: hubs, publishedRepo: input.publishedRepo, into: &trace
            )
            return true
        }
        return false
    }

    func readPictureReceipt(for input: TakeInput) -> PictureReceipt? {
        if let retainedURL = ReferenceAssetPaths.confinedURL(
            relativePath: input.retainedPath, in: project.directory, requireExisting: true
        ), let receipt = PictureReceipt.read(retainedURL) {
            return receipt
        }
        if let sourcePath = input.sourceID,
           let originalURL = ReferenceAssetPaths.confinedURL(
               relativePath: sourcePath, in: project.directory, requireExisting: true
           ), let receipt = PictureReceipt.read(originalURL) {
            return receipt
        }
        return nil
    }

    func appendReference(
        role: String,
        slot: String,
        digest: String,
        verified: Bool,
        note: String?,
        hubs: [SceneDeliveryProvenance.HubSourceSummary],
        publishedRepo: String?,
        into trace: inout PlacementTrace
    ) {
        let entry = SceneDeliveryProvenance.ReferenceIdentity(
            role: role, slot: slot, digest: digest, verified: verified,
            provenanceNote: note, hubSources: hubs, publishedRepo: publishedRepo
        )
        if !trace.references.contains(entry) { trace.references.append(entry) }
    }

    mutating func matchingTakeExcerpt(for input: TakeInput) -> TakeExcerpt? {
        for asset in project.assets {
            if let clip = asset.clip, clip.sha256 == input.digest || clip.path == input.sourceID {
                return clip.excerpt
            }
            for picture in asset.pictures {
                guard let excerpt = picture.excerpt else { continue }
                if picture.original == input.sourceID || picture.approvedCut == input.sourceID {
                    return excerpt
                }
                if let url = try? picture.source(in: project.directory),
                   cachedSHA256(of: url) == input.digest {
                    return excerpt
                }
            }
        }
        return nil
    }

    mutating func followTake(
        id: UUID,
        preferredSceneID: String,
        preferredShotID: String,
        relation: String,
        trace: inout PlacementTrace
    ) {
        guard trace.visited.insert(id).inserted else { return }
        guard let ancestor = findTake(
            id: id, preferredSceneID: preferredSceneID, preferredShotID: preferredShotID
        ) else {
            recordUnknown(
                .missingAncestor,
                "Missing ancestor take (\(relation), id \(id.uuidString.prefix(8))).",
                in: &trace
            )
            return
        }
        let info = recordEngine(for: ancestor, in: &trace)
        trace.ancestors.append(.init(
            id: ancestor.id, relation: relation, origin: ancestor.origin, engineID: info.id,
            engineName: info.displayName, variant: info.variant, outputDigest: ancestor.completedMovie?.digest
        ))
        collectAncestorsAndInputs(of: ancestor, trace: &trace)
    }

    mutating func appendFinishAncestor(
        _ record: TakeRecord,
        relation: String,
        into trace: inout PlacementTrace
    ) {
        guard trace.visited.insert(record.id).inserted else { return }
        let title = record.finish?.title ?? "Post-processing"
        trace.ancestors.append(.init(
            id: record.id, relation: relation, origin: record.origin,
            engineID: nil, engineName: "Post-processing", variant: title,
            outputDigest: record.completedMovie?.digest
        ))
    }

    func findTake(id: UUID, preferredSceneID: String? = nil, preferredShotID: String) -> TakeRecord? {
        let targetScene = preferredSceneID ?? scene.id
        if let found = try? project.take(sceneID: targetScene, shotID: preferredShotID, id: id) { return found }
        for shot in scene.shots where shot.id != preferredShotID {
            if let found = try? project.take(sceneID: scene.id, shotID: shot.id, id: id) { return found }
        }
        for otherScene in project.scenes where otherScene.id != scene.id {
            for shot in otherScene.shots {
                if let found = try? project.take(sceneID: otherScene.id, shotID: shot.id, id: id) { return found }
            }
        }
        return nil
    }

    func parseTakeSourceID(_ sourceID: String?) -> (sceneID: String, shotID: String, takeID: UUID)? {
        guard let sourceID else { return nil }
        let parts = sourceID.split(separator: "/")
        guard parts.count == 3, let uuid = UUID(uuidString: String(parts[2])) else { return nil }
        return (String(parts[0]), String(parts[1]), uuid)
    }

    func sanitizedSlot(_ raw: String) -> String {
        raw.contains("/") || raw.contains("\\") ? (raw as NSString).lastPathComponent : raw
    }
}
