import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

/// Consolidated model and media lineage report for the active placements of a scene edit.
/// Reports recorded production lineage and published model terms only; never makes legal or geographic determinations,
/// and omits private filesystem paths, credentials, prompts, and full Studio generation settings.
struct SceneDeliveryProvenance: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1
    static let lineageDisclaimer =
        "Lineage report only. Review published model terms and source rights independently; "
            + "Studio does not determine commercial eligibility or geographic permissions."

    enum UnknownCategory: String, Codable, Equatable, Sendable {
        case missingTake = "missing_take"
        case missingAncestor = "missing_ancestor"
        case unverifiableMedia = "unverifiable_media"
        case unverifiedAdapter = "unverified_adapter"
        case unverifiedReference = "unverified_reference"
        case unrecordedModelRevision = "unrecorded_model_revision"
    }

    struct HubSourceSummary: Codable, Equatable, Hashable, Sendable {
        let kind: String
        let repo: String
        let commit: String
        let path: String
        let sha256: String

        init(_ origin: HubArtifactOrigin) {
            kind = origin.kind.rawValue
            repo = origin.repo
            commit = origin.commit
            path = origin.path
            sha256 = origin.sha256
        }
    }

    struct ModelRevision: Codable, Equatable, Hashable, Sendable {
        let repo: String
        let revision: String
        let variant: String?
    }

    struct EngineSummary: Codable, Equatable, Identifiable, Sendable {
        let id: String
        let displayName: String
        let variants: [String]
        let modelRevisions: [ModelRevision]
        let hasUnrecordedRevision: Bool
        let licenseID: String?
        let licenseName: String?
        let licenseURL: String?
    }

    struct AncestorSummary: Codable, Equatable, Identifiable, Sendable {
        let id: UUID
        let relation: String
        let origin: String
        let engineID: String?
        let engineName: String
        let variant: String
        let outputDigest: String?
    }

    struct ReferenceIdentity: Codable, Equatable, Identifiable, Sendable {
        var id: String {
            "\(role):\(slot):\(digest)"
        }

        let role: String
        let slot: String
        let digest: String
        let verified: Bool
        let provenanceNote: String?
        let hubSources: [HubSourceSummary]
        let publishedRepo: String?
    }

    struct AdapterIdentity: Codable, Equatable, Identifiable, Sendable {
        var id: String {
            "\(slot):\(digest)"
        }

        let slot: String
        let digest: String
        let checkpointVerified: Bool
        let hubSources: [HubSourceSummary]
        let publishedRepo: String?
    }

    struct UnknownEntry: Codable, Equatable, Identifiable, Sendable {
        var id: String {
            "\(placementOrdinal):\(category.rawValue):\(detail)"
        }

        let placementOrdinal: Int
        let shotName: String
        let category: UnknownCategory
        let detail: String
    }

    struct PlacementReport: Codable, Equatable, Identifiable, Sendable {
        var id: UUID {
            placementID
        }

        let ordinal: Int
        let placementID: UUID
        let shotName: String
        let inFrame: Int
        let outFrameExclusive: Int
        let frameCount: Int
        let engineID: String?
        let engineName: String
        let variant: String
        let takeOrigin: String?
        let outputDigest: String?
        let finishOperations: [String]
        let ancestors: [AncestorSummary]
        let references: [ReferenceIdentity]
        let adapters: [AdapterIdentity]
        let unknownReasons: [String]
    }

    let schemaVersion: Int
    let generatedAt: String
    let sceneName: String
    let exportMode: String?
    let exportCodec: String?
    let disclaimer: String
    let enginesUsed: [EngineSummary]
    let unknownEntries: [UnknownEntry]
    let placements: [PlacementReport]

    func encodedJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    func writeReceipt(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try AtomicFile.write(encodedJSON(), to: url)
    }
}

extension ProductionProject {
    /// Consolidates lineage for the exact active placements in `edit` (and resolved `cut` ranges),
    /// excluding shots removed from the edit. Purely local; never uploads media or blocks by geography.
    func deliveryProvenance(
        scene: PrevisScene,
        edit: SceneEdit,
        cut: SceneCut? = nil,
        exportMode: SceneExportMode? = nil,
        exportCodec: SceneCodec? = nil,
        finishRecords: [TakeRecord]? = nil
    ) -> SceneDeliveryProvenance {
        let finishes = ((try? finishRecords ?? finishes(sceneID: scene.id)) ?? [])
            + ((try? takeFinishes(sceneID: scene.id)) ?? [])
        let shots = Dictionary(scene.shots.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let cutByID = Dictionary((cut?.placements ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var resolver = SceneDeliveryProvenanceResolver(project: self, scene: scene, finishes: finishes)
        var reports: [SceneDeliveryProvenance.PlacementReport] = []

        for (index, placement) in edit.placements.enumerated() {
            let shot = shots[placement.shotID]
            let resolved = cutByID[placement.placementID]
            let frameCount = resolved?.frameCount ?? shot?.frameCount ?? placement.outFrameExclusive ?? 0
            let spec = SceneDeliveryProvenanceResolver.PlacementSpec(
                ordinal: index + 1,
                placement: placement,
                shot: shot,
                resolved: resolved,
                shotName: resolved?.name ?? shot?.name ?? placement.shotID,
                inFrame: resolved?.inFrame ?? placement.inFrame ?? 0,
                outFrame: resolved?.outFrameExclusive ?? placement.outFrameExclusive ?? frameCount,
                frameCount: frameCount,
                chosenTakeID: edit.chosenTakeByShot[placement.shotID],
                sceneFinish: edit.sceneFinish
            )
            reports.append(resolver.buildPlacementReport(spec))
        }

        return SceneDeliveryProvenance(
            schemaVersion: SceneDeliveryProvenance.currentSchemaVersion,
            generatedAt: ISO8601DateFormatter().string(from: Date()),
            sceneName: scene.name,
            exportMode: exportMode?.rawValue,
            exportCodec: exportCodec?.rawValue,
            disclaimer: SceneDeliveryProvenance.lineageDisclaimer,
            enginesUsed: resolver.sortedEngines(),
            unknownEntries: resolver.unknownEntries,
            placements: reports
        )
    }

    /// Saves a sanitized local delivery provenance receipt inside the project's `scenes/<id>/exports` folder,
    /// keeping the delivered movie/clips/FCPXML folder clean and free of private project metadata.
    @discardableResult
    func saveLocalDeliveryProvenanceReceipt(
        _ report: SceneDeliveryProvenance,
        sceneID: String,
        exportedStem: String
    ) throws -> URL {
        guard !sceneID.contains("/"),
              let folder = ReferenceAssetCatalog.safeRelativeURL("scenes/\(sceneID)/exports", base: directory) else {
            throw StudioError.message("Choose a scene inside this production.")
        }
        let safeStem = exportedStem.replacingOccurrences(of: "/", with: "-")
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let file = folder.appendingPathComponent("\(safeStem)-\(stamp)-provenance.json")
        try report.writeReceipt(to: file)
        return file
    }
}

extension SceneDeliveryProvenanceResolver {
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
        if take.repair?.operation == .reframe { return "Ref2VA · ReFrame" }
        if take.request.solar != nil { return "Ref2VA · SolarRenderer INT8" }
        if take.request.controls["41.unet_name"] == .string(NativeH3Shot.checkpoint) {
            return ServerlessRenderRoute.nativeH3.title
        }
        if let parsed = try? H3VideoVariant(graph: take.request.graph) { return parsed.title }
        return take.inputs.contains { $0.role == "refpack" } ? H3VideoVariant.ref2va.title : H3VideoVariant.fl2va.title
    }
}
