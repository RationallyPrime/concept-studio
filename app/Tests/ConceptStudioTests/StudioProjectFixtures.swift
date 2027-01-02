import ConceptCore
@testable import ConceptStudio
import Foundation

/// Puts a training project in the state a test starts from, by the steps the app takes one by one.
extension StudioProject {
    mutating func importFiles(_ files: [URL], fromFolder: Bool = true) async throws {
        for file in try await Self.filesForImport(at: files, fromFolder: fromFolder) {
            try await commitImport(copyImport(file), origin: file.origin)
        }
    }

    mutating func saveCaption(id: String, text: String, final: Bool) async throws {
        try await Self.writeCaption(
            id: id, text: text, final: final, imagesDirectory: imagesDirectory, skill: skillName, profile: job.profile
        )
        applySavedCaption(id: id, text: text, final: final)
    }
}

extension VisionInspector {
    func analyze(_ urls: [URL]) async throws -> [String: ImageAnalysis] {
        try await analyze(urls, cacheIn: nil)
    }
}

extension GPUWorkspace {
    nonisolated static var h3BaseModel: String {
        ModelTable.shared.nativeRecipeRow(.minimaxH3)!.modelRef
    }
}

extension HubImportedAdapter {
    static func inspect(_ file: URL, metadata: [JSONValue]) throws -> HubAdapterVariant? {
        try inspectAdapter(file, metadata: metadata).variant
    }
}

extension VideoTrainingFormat {
    static let h3 = VideoTrainingFormat(row: ModelTable.shared.row(id: "minimax-h3")!)!
}

extension UpscaleTarget {
    init(shortSide: Int) {
        // swiftlint:disable:next force_try
        self = try! JSONDecoder().decode(Self.self, from: Data(#"{"shortSide":\#(shortSide)}"#.utf8))
    }
}
