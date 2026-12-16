import ConceptCore
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import PrevisCore
import ShotsMedia
import UniformTypeIdentifiers

/// Offline deterministic Cast & World reference sheet layout and PNG composer.
/// Draws clean sRGB panels with deterministic crops, larger allocation for priority subjects,
/// and zero visible text labels burned into the sheet pixels.
enum ShotReferenceSheetComposer {
    struct Preview: Sendable {
        let image: CGImage
        let pngData: Data
        let imageDigest: String
        let pixelSize: PixelSize
        let panels: [ShotReferenceSheet.ApprovedPanel]
        let wearerMap: [String: String]
        let sourceDigests: [String: String]
    }

    struct ResolvedPanel {
        let draft: ShotReferenceSheet.DraftPanel
        let title: String
        let sourceName: String
        let role: ShotReferenceSheet.PanelRole
        let sourcePath: String
        let sourceDigest: String
        let usedApprovedCut: Bool
        let wearerSlug: String?
        let wearerName: String?
        let image: CGImage
    }

    /// Computes exact non-overlapping top-left pixel rects in panel order, giving priority subjects
    /// strictly larger panel area than supporting panels (and exact 50% for a solo hero matching L04).
    static func layout(
        priorities: [ShotReferenceSheet.Priority],
        canvas: PixelSize
    ) -> [ShotReferenceSheet.PixelRect] {
        guard !priorities.isEmpty, canvas.width > 0, canvas.height > 0 else { return [] }
        let priorityCount = priorities.count(where: { $0 == .priority })
        let supportingCount = priorities.count - priorityCount
        let heroWeight = if priorityCount == 1, supportingCount >= 2 {
            Double(supportingCount)
        } else {
            2.0
        }
        let weights = priorities.map { $0 == .priority ? heroWeight : 1.0 }
        var rects = Array(
            repeating: ShotReferenceSheet.PixelRect(x: 0, y: 0, width: 0, height: 0),
            count: priorities.count
        )
        partition(
            indices: Array(priorities.indices),
            weights: weights,
            in: ShotReferenceSheet.PixelRect(x: 0, y: 0, width: canvas.width, height: canvas.height),
            into: &rects
        )
        return rects
    }

    static func positionDescription(
        for rect: ShotReferenceSheet.NormalizedRect,
        totalPanels: Int
    ) -> String {
        if totalPanels <= 1 { return "full frame" }
        let cx = rect.x + rect.width / 2
        let cy = rect.y + rect.height / 2
        let fullHeight = rect.height >= 0.85
        let fullWidth = rect.width >= 0.85
        let horizontal = if cx < 0.36 {
            "left"
        } else if cx > 0.64 {
            "right"
        } else {
            "center"
        }
        let vertical = if cy < 0.36 {
            "upper"
        } else if cy > 0.64 {
            "lower"
        } else {
            "middle"
        }
        if fullHeight { return horizontal }
        if fullWidth { return vertical == "middle" ? "center" : vertical }
        return "\(vertical) \(horizontal)"
    }

    private static func partition(
        indices: [Int],
        weights: [Double],
        in rect: ShotReferenceSheet.PixelRect,
        into output: inout [ShotReferenceSheet.PixelRect]
    ) {
        guard let first = indices.first else { return }
        if indices.count == 1 {
            output[first] = rect
            return
        }
        let total = indices.reduce(0.0) { $0 + weights[$1] }
        var bestSplit = 1
        var bestDistance = Double.greatestFiniteMagnitude
        var prefix = 0.0
        for split in 1 ..< indices.count {
            prefix += weights[indices[split - 1]]
            let ratio = prefix / total
            let distance = abs(ratio - 0.5)
            if distance + 1e-9 < bestDistance {
                bestDistance = distance
                bestSplit = split
            }
        }
        let leftIndices = Array(indices[0 ..< bestSplit])
        let rightIndices = Array(indices[bestSplit ..< indices.count])
        let leftWeight = leftIndices.reduce(0.0) { $0 + weights[$1] }
        let ratio = leftWeight / total

        if rect.width >= rect.height, rect.width >= 2 {
            let leftWidth = max(1, min(rect.width - 1, Int((Double(rect.width) * ratio).rounded())))
            let leftRect = ShotReferenceSheet.PixelRect(x: rect.x, y: rect.y, width: leftWidth, height: rect.height)
            let rightRect = ShotReferenceSheet.PixelRect(
                x: rect.x + leftWidth, y: rect.y, width: rect.width - leftWidth, height: rect.height
            )
            partition(indices: leftIndices, weights: weights, in: leftRect, into: &output)
            partition(indices: rightIndices, weights: weights, in: rightRect, into: &output)
        } else if rect.height >= 2 {
            let topHeight = max(1, min(rect.height - 1, Int((Double(rect.height) * ratio).rounded())))
            let topRect = ShotReferenceSheet.PixelRect(x: rect.x, y: rect.y, width: rect.width, height: topHeight)
            let bottomRect = ShotReferenceSheet.PixelRect(
                x: rect.x, y: rect.y + topHeight, width: rect.width, height: rect.height - topHeight
            )
            partition(indices: leftIndices, weights: weights, in: topRect, into: &output)
            partition(indices: rightIndices, weights: weights, in: bottomRect, into: &output)
        } else {
            for index in indices {
                output[index] = rect
            }
        }
    }

    static func render(
        resolved: [ResolvedPanel],
        canvas: PixelSize
    ) throws -> Preview {
        guard !resolved.isEmpty else {
            throw StudioError.message("Add at least one Cast & World picture or plate to compose a reference sheet.")
        }
        guard canvas.width > 0, canvas.height > 0 else {
            throw StudioError.message("The shot canvas must have positive dimensions.")
        }
        let rects = layout(priorities: resolved.map(\.draft.priority), canvas: canvas)
        let renderError = StudioError.message("Could not compose the reference sheet image.")
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: canvas.width,
                  height: canvas.height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: space,
                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              ) else { throw renderError }

        // Clean opaque white backing matches approved white cuts with no text labels burned into pixels.
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: canvas.width, height: canvas.height))
        context.interpolationQuality = .high

        let totalArea = Double(canvas.width * canvas.height)
        var approvedPanels: [ShotReferenceSheet.ApprovedPanel] = []
        var wearerMap: [String: String] = [:]
        var sourceDigests: [String: String] = [:]

        for (order, (item, pixelRect)) in zip(resolved, rects).enumerated() {
            let crop = item.draft.crop.clamped()
            let cropped = try croppedImage(item.image, crop: crop)
            drawContain(cropped, in: pixelRect, canvasHeight: canvas.height, context: context)

            let normalized = ShotReferenceSheet.NormalizedRect(
                x: Double(pixelRect.x) / Double(canvas.width),
                y: Double(pixelRect.y) / Double(canvas.height),
                width: Double(pixelRect.width) / Double(canvas.width),
                height: Double(pixelRect.height) / Double(canvas.height)
            )
            let area = Double(pixelRect.width * pixelRect.height) / totalArea
            let position = positionDescription(for: normalized, totalPanels: resolved.count)
            approvedPanels.append(ShotReferenceSheet.ApprovedPanel(
                id: item.draft.id,
                order: order,
                source: item.draft.source,
                title: item.title,
                sourceName: item.sourceName,
                role: item.role,
                priority: item.draft.priority,
                position: position,
                rect: normalized,
                pixelRect: pixelRect,
                areaFraction: area,
                crop: crop,
                sourcePath: item.sourcePath,
                sourceDigest: item.sourceDigest,
                usedApprovedCut: item.usedApprovedCut,
                wearerSlug: item.wearerSlug,
                wearerName: item.wearerName
            ))
            sourceDigests[item.sourcePath] = item.sourceDigest
            if case let .assetPicture(slug, _) = item.draft.source, let wearer = item.wearerSlug {
                wearerMap[slug] = wearer
            }
        }

        guard let sheetImage = context.makeImage() else { throw renderError }
        let pngData = try encodePNG(sheetImage)
        let imageDigest = SHA256.hash(data: pngData).map { String(format: "%02x", $0) }.joined()
        return Preview(
            image: sheetImage,
            pngData: pngData,
            imageDigest: imageDigest,
            pixelSize: canvas,
            panels: approvedPanels,
            wearerMap: wearerMap,
            sourceDigests: sourceDigests
        )
    }

    private static func encodePNG(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, UTType.png.identifier as CFString, 1, nil
        ) else {
            throw StudioError.message("Could not encode the reference sheet PNG.")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw StudioError.message("Could not finalize the reference sheet PNG.")
        }
        return data as Data
    }

    private static func croppedImage(_ image: CGImage, crop: ShotReferenceSheet.NormalizedRect) throws -> CGImage {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else {
            throw StudioError.message("A source image for the reference sheet is empty.")
        }
        if crop == .full { return image }
        let x = min(max(Int((crop.x * Double(width)).rounded(.down)), 0), width - 1)
        let y = min(max(Int((crop.y * Double(height)).rounded(.down)), 0), height - 1)
        let cropWidth = max(1, min(width - x, Int((crop.width * Double(width)).rounded())))
        let cropHeight = max(1, min(height - y, Int((crop.height * Double(height)).rounded())))
        guard let result = image.cropping(to: CGRect(x: x, y: y, width: cropWidth, height: cropHeight)) else {
            throw StudioError.message("Could not crop a reference sheet source image.")
        }
        return result
    }

    private static func drawContain(
        _ image: CGImage,
        in pixelRect: ShotReferenceSheet.PixelRect,
        canvasHeight: Int,
        context: CGContext
    ) {
        let boxX = Double(pixelRect.x)
        let boxY = Double(canvasHeight - pixelRect.y - pixelRect.height)
        let boxW = Double(pixelRect.width)
        let boxH = Double(pixelRect.height)
        let scale = min(boxW / Double(image.width), boxH / Double(image.height))
        let drawW = Double(image.width) * scale
        let drawH = Double(image.height) * scale
        let drawRect = CGRect(
            x: boxX + (boxW - drawW) / 2,
            y: boxY + (boxH - drawH) / 2,
            width: drawW,
            height: drawH
        )
        context.saveGState()
        context.clip(to: CGRect(x: boxX, y: boxY, width: boxW, height: boxH))
        context.draw(image, in: drawRect)
        context.restoreGState()
    }
}

extension ProductionProject {
    /// Composes a local offline preview from the given draft without modifying disk or approved state.
    /// Never silently substitutes an uncut original when the asset requires an approved cut.
    func previewReferenceSheet(
        scene: PrevisScene,
        shot: Shot,
        plan: ShotPlan,
        draft: ShotReferenceSheet.Draft
    ) throws -> ShotReferenceSheetComposer.Preview {
        let resolved = try draft.panels.map { panel in
            try resolveReferenceSheetPanel(panel, scene: scene, plan: plan)
        }
        let canvas = draft.canvasSize(defaultingTo: shot.canvas.pixelSize)
        return try ShotReferenceSheetComposer.render(resolved: resolved, canvas: canvas)
    }

    /// Composes, persists an immutable content-addressed PNG, and records the approved sheet + panel map
    /// with the shot. When `reviewedPreview` is supplied, verifies live sources still produce the exact
    /// reviewed sheet digest, panel map, wearer map, and source digests before approving.
    /// Leaves H3 RefPack bundles completely untouched.
    func approveReferenceSheet(
        scene: PrevisScene,
        shot: Shot,
        plan: ShotPlan,
        draft: ShotReferenceSheet.Draft,
        reviewedPreview: ShotReferenceSheetComposer.Preview? = nil
    ) throws -> ShotReferenceSheet {
        try requireWritableScene(scene.id)
        _ = try referenceSheet(sceneID: scene.id, shotID: shot.id)
        let preview = try previewReferenceSheet(scene: scene, shot: shot, plan: plan, draft: draft)
        if let reviewedPreview {
            guard preview.imageDigest == reviewedPreview.imageDigest,
                  preview.sourceDigests == reviewedPreview.sourceDigests,
                  preview.wearerMap == reviewedPreview.wearerMap,
                  preview.panels == reviewedPreview.panels else {
                throw StudioError.message(
                    "Source imagery or shot bindings changed after this preview was drawn. "
                        + "Review the refreshed preview before approving."
                )
            }
        }
        let digest = preview.imageDigest
        let relativePath = "inputs/\(digest)/reference-sheet.png"
        guard let target = ReferenceAssetPaths.confinedURL(
            relativePath: relativePath, in: directory, requireExisting: false
        ) else {
            throw StudioError.message("Restore the production inputs folder before approving the sheet.")
        }
        let files = FileManager.default
        let alreadyValid = files.fileExists(atPath: target.path)
            && (try? RunArtifacts.sha256(of: target)) == digest
        if !alreadyValid {
            try files.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let pending = target.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).partial")
            defer { try? files.removeItem(at: pending) }
            try preview.pngData.write(to: pending, options: .atomic)
            if files.fileExists(atPath: target.path) {
                _ = try files.replaceItemAt(target, withItemAt: pending)
            } else {
                try files.moveItem(at: pending, to: target)
            }
        }
        let approved = ShotReferenceSheet.Approved(
            id: UUID(),
            approvedAt: ISO8601DateFormatter().string(from: Date()),
            imagePath: relativePath,
            imageDigest: digest,
            pixelWidth: preview.pixelSize.width,
            pixelHeight: preview.pixelSize.height,
            panels: preview.panels,
            wearerMap: preview.wearerMap,
            sourceDigests: preview.sourceDigests
        )
        let sheet = ShotReferenceSheet(draft: draft, approved: approved)
        try saveReferenceSheet(sheet, sceneID: scene.id, shotID: shot.id)
        return sheet
    }

    private func resolveReferenceSheetPanel(
        _ panel: ShotReferenceSheet.DraftPanel,
        scene: PrevisScene,
        plan: ShotPlan
    ) throws -> ShotReferenceSheetComposer.ResolvedPanel {
        guard panel.crop.isValid else {
            throw StudioError.message("A reference sheet panel has an invalid crop rectangle.")
        }
        switch panel.source {
        case let .assetPicture(slug, pictureID):
            guard let asset = assets.first(where: { $0.slug == slug }) else {
                throw StudioError.message("“\(slug)” is no longer in Cast & World.")
            }
            guard let picture = asset.pictures.first(where: { $0.id == pictureID }) else {
                throw StudioError.message("A selected picture for “\(asset.name)” is missing from Cast & World.")
            }
            let relativePath: String
            let usedCut: Bool
            if asset.requiresCut {
                guard let cutPath = picture.approvedCut else {
                    throw StudioError.message(
                        "Approve a cut for “\(asset.name)” (“\(picture.name)”) in Cast & World before adding it "
                            + "to the reference sheet. Uncut originals cannot be substituted."
                    )
                }
                relativePath = cutPath
                usedCut = true
            } else if let cutPath = picture.approvedCut {
                relativePath = cutPath
                usedCut = true
            } else {
                relativePath = picture.original
                usedCut = false
            }
            guard let url = ReferenceAssetCatalog.safeRelativeURL(relativePath, base: directory),
                  try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw StudioError.message(
                    "The picture “\(picture.name)” for “\(asset.name)” is missing from this project."
                )
            }
            let digest = try RunArtifacts.sha256(of: url)
            let image = try PlateImages.read(url, name: picture.name)
            let wearerSlug = asset.role == .outfit ? plan.routes.first { $0.slug == slug }?.wornBy : nil
            let wearerName = wearerSlug.flatMap { slug in assets.first { $0.slug == slug }?.name ?? slug }
            return ShotReferenceSheetComposer.ResolvedPanel(
                draft: panel,
                title: asset.name,
                sourceName: picture.name,
                role: ShotReferenceSheet.PanelRole(assetRole: asset.role),
                sourcePath: relativePath,
                sourceDigest: digest,
                usedApprovedCut: usedCut,
                wearerSlug: wearerSlug,
                wearerName: wearerName,
                image: image
            )
        case let .locationPlate(plateID):
            guard let plate = scene.plates.first(where: { $0.id == plateID }) else {
                throw StudioError.message("The selected set plate is no longer in this scene.")
            }
            let url = try PlateImages.url(of: plate, in: PlateImages.folder(inProject: directory))
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw StudioError.message("The plate image for “\(plate.name)” is missing from Shots/Plates.")
            }
            let digest = try RunArtifacts.sha256(of: url)
            let image = try PlateImages.read(url, name: plate.name)
            return ShotReferenceSheetComposer.ResolvedPanel(
                draft: panel,
                title: plate.name,
                sourceName: plate.file,
                role: .plate,
                sourcePath: "Shots/Plates/\(plate.file)",
                sourceDigest: digest,
                usedApprovedCut: false,
                wearerSlug: nil,
                wearerName: nil,
                image: image
            )
        }
    }
}
