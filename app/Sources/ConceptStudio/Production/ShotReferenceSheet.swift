import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

/// Shot-scoped Cast & World reference sheet draft and immutable approved snapshot.
/// Persisted beside the shot plan without modifying H3 RefPack bundles.
struct ShotReferenceSheet: Codable, Equatable, Sendable {
    static let currentVersion = 1

    enum Source: Codable, Equatable, Hashable, Sendable {
        case assetPicture(assetSlug: String, pictureID: UUID)
        case locationPlate(plateID: String)
    }

    enum Priority: String, Codable, CaseIterable, Identifiable, Sendable {
        case priority
        case supporting

        var id: Self {
            self
        }

        var title: String {
            self == .priority ? "Priority" : "Standard"
        }
    }

    enum PanelRole: String, Codable, Equatable, Sendable {
        case character, subject, outfit, item, location, style, reference, plate

        var displayName: String {
            switch self {
            case .character: "Person"
            case .subject: "Subject"
            case .outfit: "Outfit"
            case .item: "Item"
            case .location: "Place"
            case .style: "Style"
            case .reference: "Reference"
            case .plate: "Plate"
            }
        }

        init(assetRole: ReferenceAssetRole) {
            switch assetRole {
            case .character: self = .character
            case .subject: self = .subject
            case .outfit: self = .outfit
            case .item: self = .item
            case .location: self = .location
            case .style: self = .style
            case .reference, .audio, .motion, .video: self = .reference
            }
        }
    }

    /// Top-left-origin normalized rectangle in `[0, 1] x [0, 1]`.
    struct NormalizedRect: Codable, Equatable, Hashable, Sendable {
        static let full = Self(x: 0, y: 0, width: 1, height: 1)
        static let upperBody = Self(x: 0.1, y: 0, width: 0.8, height: 0.65)
        static let portraitHead = Self(x: 0.2, y: 0, width: 0.6, height: 0.45)
        static let centerSquare = Self(x: 0.15, y: 0.15, width: 0.7, height: 0.7)

        var x: Double
        var y: Double
        var width: Double
        var height: Double

        var areaFraction: Double {
            max(0, width) * max(0, height)
        }

        var isValid: Bool {
            x.isFinite && y.isFinite && width.isFinite && height.isFinite
                && x >= 0 && y >= 0 && width > 0 && height > 0
                && x + width <= 1.000_001 && y + height <= 1.000_001
        }

        func clamped() -> Self {
            let cx = min(max(x.isFinite ? x : 0, 0), 0.99)
            let cy = min(max(y.isFinite ? y : 0, 0), 0.99)
            let cw = min(max(width.isFinite ? width : 1, 0.01), 1 - cx)
            let ch = min(max(height.isFinite ? height : 1, 0.01), 1 - cy)
            return Self(x: cx, y: cy, width: cw, height: ch)
        }

        var summary: String {
            if self == .full { return "Full frame" }
            let pct: (Double) -> Int = { Int(($0 * 100).rounded()) }
            return "\(pct(width))%×\(pct(height))% @ (\(pct(x))%, \(pct(y))%)"
        }
    }

    /// Top-left-origin integer pixel rectangle on the sheet canvas.
    struct PixelRect: Codable, Equatable, Hashable, Sendable {
        let x: Int
        let y: Int
        let width: Int
        let height: Int
    }

    struct DraftPanel: Codable, Equatable, Identifiable, Sendable {
        var id: UUID
        var source: Source
        var priority: Priority
        var crop: NormalizedRect

        init(
            id: UUID = UUID(),
            source: Source,
            priority: Priority,
            crop: NormalizedRect = .full
        ) {
            self.id = id
            self.source = source
            self.priority = priority
            self.crop = crop
        }
    }

    struct Draft: Codable, Equatable, Sendable {
        var panels: [DraftPanel] = []
        var canvasWidth: Int?
        var canvasHeight: Int?

        func canvasSize(defaultingTo fallback: PixelSize) -> PixelSize {
            if let width = canvasWidth, let height = canvasHeight, width > 0, height > 0 {
                return PixelSize(width: width, height: height)
            }
            return fallback
        }
    }

    struct ApprovedPanel: Codable, Equatable, Identifiable, Sendable {
        let id: UUID
        let order: Int
        let source: Source
        let title: String
        let sourceName: String
        let role: PanelRole
        let priority: Priority
        let position: String
        let rect: NormalizedRect
        let pixelRect: PixelRect
        let areaFraction: Double
        let crop: NormalizedRect
        let sourcePath: String
        let sourceDigest: String
        let usedApprovedCut: Bool
        let wearerSlug: String?
        let wearerName: String?
    }

    struct Approved: Codable, Equatable, Sendable {
        let id: UUID
        let approvedAt: String
        let imagePath: String
        let imageDigest: String
        let pixelWidth: Int
        let pixelHeight: Int
        let panels: [ApprovedPanel]
        let wearerMap: [String: String]
        let sourceDigests: [String: String]
    }

    enum ValidationIssue: Equatable, Identifiable, Sendable {
        case sheetFileMissing(path: String)
        case sheetFileModified(path: String)
        case sourceMissing(panelTitle: String, detail: String)
        case missingApprovedCut(assetName: String, pictureName: String)
        case sourceChanged(panelTitle: String, path: String)
        case wearerChanged(outfitName: String, approvedWearer: String?, currentWearer: String?)

        var id: String {
            message
        }

        var message: String {
            switch self {
            case let .sheetFileMissing(path):
                "The approved reference sheet file is missing (\(path)). Approve a fresh sheet."
            case let .sheetFileModified(path):
                "The approved reference sheet file changed on disk (\(path)). Approve a fresh sheet."
            case let .sourceMissing(title, detail):
                "“\(title)” is no longer available (\(detail)). Update the sheet and approve again."
            case let .missingApprovedCut(assetName, pictureName):
                "“\(assetName)” (“\(pictureName)”) needs an approved cut in Cast & World before another approval."
            case let .sourceChanged(title, path):
                "Source imagery for “\(title)” changed since approval (\(path)). Review and approve a fresh sheet."
            case let .wearerChanged(outfitName, approvedWearer, currentWearer):
                "Wearer mapping for “\(outfitName)” changed from \(approvedWearer ?? "none") to "
                    + "\(currentWearer ?? "none"). Review and approve a fresh sheet."
            }
        }
    }

    var version = Self.currentVersion
    var draft = Draft()
    var approved: Approved?

    /// LTX rounds the size it renders, and Ingredients needs a sheet of exactly that size.
    static func canvas(for shot: Shot, plan: ShotPlan) -> PixelSize {
        let rendered = shot.model == .ltx25 ? try? ShotFrame(shot: shot, plan: plan).resolution() : nil
        return (rendered ?? shot.canvas).pixelSize
    }

    func draftMatchesApproved(canvas: PixelSize) -> Bool {
        guard let approved,
              approved.pixelWidth == canvas.width, approved.pixelHeight == canvas.height,
              draft.panels.count == approved.panels.count else { return false }
        return zip(draft.panels, approved.panels).allSatisfy { panel, saved in
            panel.source == saved.source
                && panel.priority == saved.priority
                && panel.crop.clamped() == saved.crop
        }
    }
}

extension ProductionProject {
    func referenceSheet(sceneID: String, shotID: String) throws -> ShotReferenceSheet? {
        let url = try referenceSheetURL(sceneID: sceneID, shotID: shotID)
        do {
            let data = try Data(contentsOf: url)
            guard let sheet = try? JSONDecoder().decode(ShotReferenceSheet.self, from: data),
                  sheet.version == ShotReferenceSheet.currentVersion else {
                throw StudioError.message(
                    "The reference sheet \(url.lastPathComponent) is not in the current format and was left untouched."
                )
            }
            return sheet
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    func saveReferenceSheet(_ sheet: ShotReferenceSheet, sceneID: String, shotID: String) throws {
        try requireWritableScene(sceneID)
        // Refuse to overwrite an existing corrupted or unsupported-version reference-sheet.json.
        _ = try referenceSheet(sceneID: sceneID, shotID: shotID)
        let url = try referenceSheetURL(sceneID: sceneID, shotID: shotID)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try AtomicFile.write(encoder.encode(sheet), to: url)
    }

    /// Saves draft edits beside the shot while preserving any existing approved snapshot untouched.
    @discardableResult
    func saveReferenceSheetDraft(
        _ draft: ShotReferenceSheet.Draft,
        sceneID: String,
        shotID: String
    ) throws -> ShotReferenceSheet {
        let existing = try referenceSheet(sceneID: sceneID, shotID: shotID)
        let updated = ShotReferenceSheet(draft: draft, approved: existing?.approved)
        try saveReferenceSheet(updated, sceneID: sceneID, shotID: shotID)
        return updated
    }

    /// Builds a default ordered draft from the shot's Cast & World bindings and attached plate:
    /// characters first (Priority), then outfits, props, locations/references, and the shot's plate (Standard).
    func suggestedReferenceSheetDraft(
        scene: PrevisScene,
        shot: Shot,
        plan: ShotPlan
    ) -> ShotReferenceSheet.Draft {
        let orderRank: (ReferenceAssetRole) -> Int = { role in
            switch role {
            case .character, .subject: 0
            case .outfit: 1
            case .item: 2
            case .location: 3
            case .reference: 4
            case .style: 5
            case .audio, .motion, .video: 6
            }
        }
        let orderedAssets = plan.routes.compactMap { route in
            assets.first { $0.slug == route.slug && $0.role.defaultMediaKind == .image && !$0.pictures.isEmpty }
        }.enumerated().sorted { lhs, rhs in
            let leftRank = orderRank(lhs.element.role)
            let rightRank = orderRank(rhs.element.role)
            return leftRank != rightRank ? leftRank < rightRank : lhs.offset < rhs.offset
        }.map(\.element)

        var panels: [ShotReferenceSheet.DraftPanel] = orderedAssets.compactMap { asset in
            guard let picture = asset.pictures.first else { return nil }
            let priority: ShotReferenceSheet.Priority =
                asset.role == .character || asset.role == .subject ? .priority : .supporting
            return ShotReferenceSheet.DraftPanel(
                source: .assetPicture(assetSlug: asset.slug, pictureID: picture.id),
                priority: priority
            )
        }
        if let plateID = shot.plateID, scene.plates.contains(where: { $0.id == plateID }) {
            panels.append(ShotReferenceSheet.DraftPanel(
                source: .locationPlate(plateID: plateID),
                priority: .supporting
            ))
        }
        return ShotReferenceSheet.Draft(panels: panels)
    }

    /// Validates an approved sheet against on-disk bytes and current shot/cast sources without rebuilding anything.
    func validateApprovedReferenceSheet(
        _ approved: ShotReferenceSheet.Approved,
        scene: PrevisScene,
        shot _: Shot,
        plan: ShotPlan
    ) -> [ShotReferenceSheet.ValidationIssue] {
        var issues: [ShotReferenceSheet.ValidationIssue] = []
        if let sheetURL = ReferenceAssetPaths.confinedURL(
            relativePath: approved.imagePath, in: directory, requireExisting: true
        ) {
            if (try? RunArtifacts.sha256(of: sheetURL)) != approved.imageDigest {
                issues.append(.sheetFileModified(path: approved.imagePath))
            }
        } else {
            issues.append(.sheetFileMissing(path: approved.imagePath))
        }

        for panel in approved.panels {
            issues += validateApprovedPanel(panel, approved: approved, scene: scene, plan: plan)
        }
        return issues
    }

    private func validateApprovedPanel(
        _ panel: ShotReferenceSheet.ApprovedPanel,
        approved: ShotReferenceSheet.Approved,
        scene: PrevisScene,
        plan: ShotPlan
    ) -> [ShotReferenceSheet.ValidationIssue] {
        var issues: [ShotReferenceSheet.ValidationIssue] = []
        if approved.sourceDigests[panel.sourcePath] != panel.sourceDigest {
            issues.append(.sourceChanged(panelTitle: panel.title, path: panel.sourcePath))
        }
        switch panel.source {
        case let .assetPicture(slug, pictureID):
            issues += validateAssetPanel(panel, slug: slug, pictureID: pictureID, plan: plan)
        case let .locationPlate(plateID):
            issues += validatePlatePanel(panel, plateID: plateID, scene: scene)
        }
        return issues
    }

    private func validateAssetPanel(
        _ panel: ShotReferenceSheet.ApprovedPanel,
        slug: String,
        pictureID: UUID,
        plan: ShotPlan
    ) -> [ShotReferenceSheet.ValidationIssue] {
        guard let asset = assets.first(where: { $0.slug == slug }) else {
            return [.sourceMissing(panelTitle: panel.title, detail: "asset “\(slug)” removed")]
        }
        guard let picture = asset.pictures.first(where: { $0.id == pictureID }) else {
            return [.sourceMissing(panelTitle: panel.title, detail: "picture “\(panel.sourceName)” removed")]
        }
        let livePath: String
        if asset.requiresCut {
            guard let cut = picture.approvedCut else {
                return [.missingApprovedCut(assetName: asset.name, pictureName: picture.name)]
            }
            livePath = cut
        } else {
            livePath = picture.approvedCut ?? picture.original
        }
        var issues: [ShotReferenceSheet.ValidationIssue] = []
        if livePath != panel.sourcePath {
            issues.append(.sourceChanged(panelTitle: asset.name, path: livePath))
        } else if let url = ReferenceAssetCatalog.safeRelativeURL(livePath, base: directory),
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            if (try? RunArtifacts.sha256(of: url)) != panel.sourceDigest {
                issues.append(.sourceChanged(panelTitle: asset.name, path: livePath))
            }
        } else {
            issues.append(.sourceMissing(panelTitle: asset.name, detail: "file missing at \(livePath)"))
        }
        if asset.role == .outfit {
            let currentWearer = plan.routes.first { $0.slug == slug }?.wornBy
            if currentWearer != panel.wearerSlug {
                issues.append(.wearerChanged(
                    outfitName: asset.name, approvedWearer: panel.wearerSlug, currentWearer: currentWearer
                ))
            }
        }
        return issues
    }

    private func validatePlatePanel(
        _ panel: ShotReferenceSheet.ApprovedPanel,
        plateID: String,
        scene: PrevisScene
    ) -> [ShotReferenceSheet.ValidationIssue] {
        guard let plate = scene.plates.first(where: { $0.id == plateID }) else {
            return [.sourceMissing(panelTitle: panel.title, detail: "plate removed from scene")]
        }
        let livePath = "Shots/Plates/\(plate.file)"
        if livePath != panel.sourcePath {
            return [.sourceChanged(panelTitle: plate.name, path: livePath)]
        }
        guard let url = try? PlateImages.url(of: plate, in: PlateImages.folder(inProject: directory)),
              FileManager.default.fileExists(atPath: url.path) else {
            return [.sourceMissing(panelTitle: plate.name, detail: "plate file missing at \(livePath)")]
        }
        if (try? RunArtifacts.sha256(of: url)) != panel.sourceDigest {
            return [.sourceChanged(panelTitle: plate.name, path: livePath)]
        }
        return []
    }

    private func referenceSheetURL(sceneID: String, shotID: String) throws -> URL {
        guard !sceneID.contains("/"), !shotID.contains("/"),
              let url = ReferenceAssetCatalog.safeRelativeURL(
                  "scenes/\(sceneID)/shots/\(shotID)/reference-sheet.json",
                  base: directory
              ) else {
            throw StudioError.message("Choose a shot inside this production.")
        }
        return url
    }
}
