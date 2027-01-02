import ConceptCore
import Foundation

@MainActor extension StudioSession {
    /// Has a voice say a character's lines and keeps the recording in the film. The Audition button and an AI app's
    /// voice job both come here. `id` is the recording's name when it is known beforehand. `keepsScript` leaves the
    /// lines
    /// and direction saved for the character alone.
    func recordVoice(
        _ request: VoiceAuditionRequest, as id: UUID = UUID(), for role: UUID, in film: ProductionProject,
        keepsScript: Bool = false,
        transport: any HTTPTransport, realtimeTransport: any VoiceRealtimeTransport = URLSessionRealtimeTransport()
    ) async throws -> VoiceAuditionRecord {
        try await requireFilmMayGo(to: request.provider.keyProvider, film: film)
        let client = VoiceCastingClient(keys: keyStore, transport: transport, realtimeTransport: realtimeTransport)
        let result = try await client.audition(request)
        try Task.checkCancellation()
        let measured = try await VoiceAudioInspector.inspect(
            data: result.audioData, fileExtension: result.audioFormat.fileExtension
        )
        try Task.checkCancellation()
        guard var updated = production, updated.id == film.id, updated.assets.contains(where: { $0.id == role }) else {
            throw StudioError.message("The film was closed before the recording arrived, so it was not kept.")
        }
        let saved = try updated.saveVoiceAudition(
            result, as: id, measuredFormat: measured, keepsScript: keepsScript, for: role
        )
        production = updated
        return saved
    }
}
