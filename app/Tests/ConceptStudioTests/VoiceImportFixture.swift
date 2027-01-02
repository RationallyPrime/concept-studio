@testable import ConceptStudio
import Foundation

/// Both halves of an import, as the casting page runs them.
extension VoiceCastingTransfer {
    static func importLocalAudio(
        audioURL: URL, metadataURL: URL? = nil, into project: inout ProductionProject, assetID: UUID
    ) async throws -> [VoiceAuditionRecord] {
        let prepared = try await prepareLocalAudio(audioURL: audioURL, metadataURL: metadataURL)
        return try apply(prepared, to: &project, assetID: assetID).recordings
    }

    static func importJSON(
        jsonURL: URL, roleName: String, into project: inout ProductionProject, assetID: UUID
    ) async throws -> [VoiceAuditionRecord] {
        let prepared = try await prepareJSON(jsonURL: jsonURL, roleName: roleName)
        return try apply(prepared, to: &project, assetID: assetID).recordings
    }
}
