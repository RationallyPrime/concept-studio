import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia
import SwiftUI

/// The model an adapter was trained on. It works on no other. Raw values are the model table's ids.
enum AdapterModel: String, Sendable {
    case h3 = "minimax-h3"
    case ltx25 = "ltx-2.5"
    case h3Image = "minimax-h3-image"

    init(_ model: ShotRenderModel) {
        self = switch model {
        case .h3: .h3
        case .ltx25: .ltx25
        }
    }

    var title: String {
        switch self {
        case .h3: "H3"
        case .ltx25: "LTX-2.5"
        case .h3Image: "H3 Image"
        }
    }

    /// Ends "Choose …" when the current adapter can't be used.
    var alternatives: String {
        switch self {
        case .h3: "an H3 adapter or RefPack"
        case .ltx25: "an LTX-2.5 adapter or use Text only"
        case .h3Image: "an H3 Image adapter or RefPack"
        }
    }

    /// Ends "Adds it to a character in Cast & World, for …".
    var use: String {
        switch self {
        case .h3: "MiniMax H3 shots"
        case .ltx25: "LTX-2.5 shots"
        case .h3Image: "H3 Image pictures"
        }
    }

    /// Why Studio can't make anything with these adapters now, or nil when it can.
    /// Ask before offering or promising one.
    func limit(loadsAdapters: Bool = ServerlessRenderRoute.stillWorkerLoadsAdapters) -> String? {
        self == .h3Image && !loadsAdapters ? "Studio’s pictures can’t use H3 Image adapters yet." : nil
    }

    /// Ends a refusal to import an adapter.
    static func importable(loadsAdapters: Bool = ServerlessRenderRoute.stillWorkerLoadsAdapters) -> String {
        h3Image.limit(loadsAdapters: loadsAdapters) == nil
            ? "Choose an H3 video, H3 Image or LTX-2.5 identity adapter."
            : "Choose an H3 video or LTX-2.5 identity adapter."
    }
}

/// What the Cast & World list says about an asset's adapter.
extension AdapterModel {
    private static let waiting = "Adapter can’t be used yet"

    static func status(of asset: ProductionAsset, loadsAdapters: Bool) -> String? {
        if asset.hubAdapters.isEmpty { return nil }
        return asset.hubAdapters.contains { $0.renderModel.limit(loadsAdapters: loadsAdapters) == nil }
            ? "Imported adapter ready" : waiting
    }

    static func status(of training: ProjectTrainingRecord, loadsAdapters: Bool) -> String {
        switch training.latestAdapterResult?.state {
        case .pushed, .saved:
            let model = training.runs.max { $0.startedAt < $1.startedAt }?.adapterModel
            return model?.limit(loadsAdapters: loadsAdapters) == nil ? "Adapter ready" : waiting
        case .training: return "Adapter training"
        case .pending: return "Awaiting delivery"
        case .failed: return "Training failed"
        case nil: return "Linked adapter"
        }
    }
}

extension EnvironmentValues {
    /// Whether pictures can use adapters. Tests set it to see both states.
    @Entry var stillWorkerLoadsAdapters = ServerlessRenderRoute.stillWorkerLoadsAdapters
}

extension TrainingRun {
    /// Nil for a model a film can't use.
    var adapterModel: AdapterModel? {
        modelRow().flatMap { AdapterModel(rawValue: $0.id) }
    }
}

extension HubImportedAdapter {
    static func namesH3Image(_ normalized: String) -> Bool {
        normalized.replacingOccurrences(of: "_", with: "").contains("h3image")
    }

    /// H3 video and H3 Image have the same layer sizes, so only a declared base tells their adapters apart.
    /// Nil when nothing names H3 Image.
    static func inspectH3Image(
        _ header: SafetensorsHeader.Parsed, metadata: [JSONValue]
    ) throws -> Inspection? {
        let own = modelValues(headerJSON(header.metadata)).map(normalizeToken)
        let companions = metadata.flatMap(modelValues).map(normalizeToken)
        guard (own + companions).contains(where: namesH3Image) else { return nil }
        guard own.contains(where: namesH3Image) || !own.contains(where: isH3VideoValue),
              !(own + companions).contains(where: { $0.contains("fl2va") || $0.contains("ref2va") }) else {
            throw StudioError.message(
                "This adapter names both H3 video and H3 Image as its base model. Check which one it was trained on."
            )
        }
        try validateH3Weights(header, for: .h3Image)
        return Inspection(model: .h3Image, variant: .h3Image)
    }

    /// Check a file just before it is sent. A training run says which model it used, and an imported
    /// adapter was accepted for H3 Image, so a silent file is judged by its weights alone.
    static func checkH3Image(_ file: URL) throws {
        let header = try SafetensorsHeader.read(at: file)
        let own = modelValues(headerJSON(header.metadata)).map(normalizeToken)
        guard own.contains(where: namesH3Image) || !own.contains(where: isH3VideoValue) else {
            throw StudioError.message(
                "\(file.lastPathComponent) was trained on H3 video. Choose an adapter trained on H3 Image."
            )
        }
        try validateH3Weights(header, for: .h3Image)
    }
}
