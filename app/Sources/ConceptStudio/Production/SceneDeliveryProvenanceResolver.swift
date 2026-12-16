import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

/// Walks active placements, finishes, parents, previous-shot keys, and F60 take excerpts
/// to consolidate a sanitized `SceneDeliveryProvenance` without exposing private paths or prompts.
struct SceneDeliveryProvenanceResolver {
    struct PlacementSpec {
        let ordinal: Int
        let placement: SceneEdit.Placement
        let shot: Shot?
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
        var revisions: [String: String] = [:]
        let licenseID: String?
        let licenseName: String?
        let licenseURL: String?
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
    private(set) var unknownEntries: [SceneDeliveryProvenance.UnknownEntry] = []

    init(project: ProductionProject, scene: PrevisScene, finishes: [TakeRecord]) {
        self.project = project
        self.scene = scene
        self.finishes = finishes
    }

    mutating func buildPlacementReport(_ spec: PlacementSpec) -> SceneDeliveryProvenance.PlacementReport {
        var trace = PlacementTrace(ordinal: spec.ordinal, shotName: spec.shotName)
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

        let engine = recordEngine(for: take)
        trace.visited.insert(take.id)
        collectActiveFinishes(for: take, spec: spec, trace: &trace)
        collectAncestorsAndInputs(of: take, trace: &trace)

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
            outputDigest: take.completedMovie?.digest,
            finishOperations: trace.finishOps,
            ancestors: trace.ancestors,
            references: trace.references,
            adapters: trace.adapters,
            unknownReasons: trace.unknownReasons
        )
    }

    func sortedEngines() -> [SceneDeliveryProvenance.EngineSummary] {
        engines.values.sorted { $0.displayName < $1.displayName }.map { bucket in
            SceneDeliveryProvenance.EngineSummary(
                id: bucket.id,
                displayName: bucket.displayName,
                variants: bucket.variants.sorted(),
                modelRevisions: bucket.revisions,
                licenseID: bucket.licenseID,
                licenseName: bucket.licenseName,
                licenseURL: bucket.licenseURL
            )
        }
    }
}

private extension SceneDeliveryProvenanceResolver {
    var assetBySlug: [String: ProductionAsset] {
        Dictionary(project.assets.map { ($0.slug, $0) }, uniquingKeysWith: { first, _ in first })
    }

    mutating func recordUnknown(
        _ category: SceneDeliveryProvenance.UnknownCategory,
        _ detail: String,
        in trace: inout PlacementTrace
    ) {
        trace.unknownReasons.append(detail)
        unknownEntries.append(.init(
            placementOrdinal: trace.ordinal,
            shotName: trace.shotName,
            category: category,
            detail: detail
        ))
    }

    func emptyReport(
        _ spec: PlacementSpec,
        unknowns: [String]
    ) -> SceneDeliveryProvenance.PlacementReport {
        .init(
            ordinal: spec.ordinal,
            placementID: spec.placement.placementID,
            shotName: spec.shotName,
            inFrame: spec.inFrame,
            outFrameExclusive: spec.outFrame,
            frameCount: spec.frameCount,
            engineID: nil,
            engineName: "Unknown",
            variant: "Unknown",
            takeOrigin: nil,
            outputDigest: nil,
            finishOperations: [],
            ancestors: [],
            references: [],
            adapters: [],
            unknownReasons: unknowns
        )
    }

    mutating func recordEngine(for take: TakeRecord) -> (id: String, displayName: String, variant: String) {
        let model = take.request.renderModel ?? .h3
        let modelID = model.rawValue
        let row = ModelTable.shared.row(id: modelID)
        let displayName = row?.displayName ?? (model == .ltx25 ? "LTX-2.5" : "MiniMax H3")
        let variant = describeVariant(for: take, model: model)

        var bucket = engines[modelID] ?? EngineBucket(
            id: modelID,
            displayName: displayName,
            licenseID: row?.license.id,
            licenseName: row?.license.name,
            licenseURL: row?.license.url
        )
        bucket.variants.insert(variant)
        if let revisions = take.execution.modelRevisions {
            for (ref, rev) in revisions {
                bucket.revisions[ref] = rev
            }
        } else if let row, let rev = row.source.revision {
            bucket.revisions[row.modelRef] = rev
        }
        engines[modelID] = bucket
        return (modelID, displayName, variant)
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
        if let parsed = try? H3VideoVariant(graph: take.request.graph) { return parsed.title }
        return take.inputs.contains { $0.role == "refpack" } ? H3VideoVariant.ref2va.title : H3VideoVariant.fl2va.title
    }

    mutating func collectActiveFinishes(
        for take: TakeRecord,
        spec: PlacementSpec,
        trace: inout PlacementTrace
    ) {
        let placementSettings = spec.placement.finish(using: spec.sceneFinish)
        let matchingPlacement = finishes.reversed().first { record in
            guard let finish = record.finish, finish.placementID == spec.placement.placementID,
                  finish.sourceTakeID == take.id, record.completedMovie != nil else { return false }
            return placementSettings.map { finish.settings == $0 } ?? false
        }
        let activeFinish = matchingPlacement ?? finishes.reversed().first { record in
            guard let finish = record.finish, finish.placementID == nil,
                  finish.sourceTakeID == take.id, record.completedMovie != nil else { return false }
            return true
        }
        guard let activeFinish, let finish = activeFinish.finish else { return }
        trace.finishOps.append(finish.title)
        if let upstreamID = finish.upstreamFinishID {
            if let upstream = finishes.first(where: { $0.id == upstreamID }) {
                if let title = upstream.finish?.title { trace.finishOps.insert(title, at: 0) }
                appendAncestor(upstream, relation: "upstream_finish", into: &trace)
            } else {
                recordUnknown(
                    .missingAncestor,
                    "Missing upstream finish receipt (\(upstreamID.uuidString.prefix(8))).",
                    in: &trace
                )
            }
        }
    }

    mutating func collectAncestorsAndInputs(of take: TakeRecord, trace: inout PlacementTrace) {
        if let parentID = take.parentTakeID {
            followTake(
                id: parentID, preferredSceneID: scene.id, preferredShotID: take.shotID,
                relation: "parent", trace: &trace
            )
        }
        for input in take.inputs {
            inspectInput(input, trace: &trace)
        }
    }

    mutating func inspectInput(_ input: TakeInput, trace: inout PlacementTrace) {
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
            appendReference(
                role: input.role, slot: slotLabel, digest: input.digest, verified: true,
                note: "RefPack reference", hubs: hubs, publishedRepo: input.publishedRepo, into: &trace
            )
            followAssetExcerpts(slug: input.sourceID ?? input.slot, trace: &trace)
        default:
            inspectMediaInput(input, slotLabel: slotLabel, hubs: hubs, trace: &trace)
        }
    }

    mutating func inspectMediaInput(
        _ input: TakeInput,
        slotLabel: String,
        hubs: [SceneDeliveryProvenance.HubSourceSummary],
        trace: inout PlacementTrace
    ) {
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
        if let retainedURL = ReferenceAssetPaths.confinedURL(
            relativePath: input.retainedPath, in: project.directory, requireExisting: true
        ), let receipt = PictureReceipt.read(retainedURL) {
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

    mutating func followAssetExcerpts(slug: String, trace: inout PlacementTrace) {
        guard let asset = assetBySlug[slug] else { return }
        let excerpts = asset.pictures.compactMap(\.excerpt) + [asset.clip?.excerpt].compactMap(\.self)
        for excerpt in excerpts {
            followTake(
                id: excerpt.takeID, preferredSceneID: excerpt.sceneID, preferredShotID: excerpt.shotID,
                relation: "excerpt_from_take", trace: &trace
            )
        }
    }

    func matchingTakeExcerpt(for input: TakeInput) -> TakeExcerpt? {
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
                   (try? RunArtifacts.sha256(of: url)) == input.digest {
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
        let info = recordEngine(for: ancestor)
        trace.ancestors.append(SceneDeliveryProvenance.AncestorSummary(
            id: ancestor.id,
            relation: relation,
            origin: ancestor.origin,
            engineID: info.id,
            engineName: info.displayName,
            variant: info.variant,
            outputDigest: ancestor.completedMovie?.digest
        ))
        collectAncestorsAndInputs(of: ancestor, trace: &trace)
    }

    mutating func appendAncestor(
        _ record: TakeRecord,
        relation: String,
        into trace: inout PlacementTrace
    ) {
        guard trace.visited.insert(record.id).inserted else { return }
        let info = recordEngine(for: record)
        trace.ancestors.append(.init(
            id: record.id, relation: relation, origin: record.origin,
            engineID: info.id, engineName: info.displayName, variant: info.variant,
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
