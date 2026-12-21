import ConceptCore
import Foundation

struct ExportedVoiceAudio: Codable, Equatable, Sendable {
    let codecName: String
    let fileExtension: String?
    let sampleRate: Int
    let channels: Int
    let duration: Double
    let integratedLUFS: Double?
    let peakDBFS: Double?

    enum CodingKeys: String, CodingKey {
        case codecName = "codec_name"
        case fileExtension = "file_extension"
        case sampleRate = "sample_rate"
        case channels
        case duration
        case integratedLUFS = "integrated_lufs"
        case peakDBFS = "peak_dbfs"
    }
}

struct ExportedVoiceRecording: Codable, Equatable, Sendable {
    let recordingID: String?
    let model: String
    let reportedModel: String?
    let apiVersion: String
    let endpoint: String?
    let requestID: String?
    let provider: String
    let voice: String
    let voiceID: String
    let role: String
    let character: String
    let lines: [String]
    let direction: String
    let language: String
    let recordedUTC: String
    let sha256: String
    let audio: ExportedVoiceAudio
    let state: String
    let production: String
    let audioFile: String
    let modelTranscript: String?
    let usage: [String: Int]?

    enum CodingKeys: String, CodingKey {
        case recordingID = "recording_id"
        case model
        case reportedModel = "reported_model"
        case apiVersion = "api_version"
        case endpoint
        case requestID = "request_id"
        case provider
        case voice
        case voiceID = "voice_id"
        case role
        case character
        case lines
        case direction
        case language
        case recordedUTC = "recorded_utc"
        case sha256
        case audio
        case state
        case production
        case audioFile = "master"
        case modelTranscript = "model_transcript"
        case usage
    }
}

struct ExportedVoiceChoice: Codable, Equatable, Sendable {
    let provider: String
    let voiceID: String
    let chosenUTC: String
    let notes: String

    enum CodingKeys: String, CodingKey {
        case provider
        case voiceID = "voice_id"
        case chosenUTC = "chosen_utc"
        case notes
    }
}

struct ExportedVoiceRoleBundle: Codable, Equatable, Sendable {
    let production: String
    let character: String
    let role: String
    let recordedAt: String
    let chosenVoice: ExportedVoiceChoice?
    let approvedRecordingID: String?
    let shortlistedVoices: [String]
    let cast: [ExportedVoiceRecording]

    enum CodingKeys: String, CodingKey {
        case production
        case character
        case role
        case recordedAt = "recorded_at"
        case chosenVoice = "chosen_voice"
        case approvedRecordingID = "approved_recording_id"
        case shortlistedVoices = "shortlisted_voices"
        case cast
    }
}

/// Asynchronous import payload prepared off the project before committing synchronously to live state.
struct PreparedVoiceRecording: Sendable {
    let result: VoiceAuditionResult
    let measuredFormat: VoiceAudioMetadata
    let originalFilename: String
    let exportedRecordingID: String?
    let state: String?
}

struct PreparedVoiceImport: Sendable {
    var recordings: [PreparedVoiceRecording] = []
    var chosenVoice: VoiceChoice?
    var approvedExportedID: String?
    var shortlistedVoices: [String] = []
    var restoresApprovedFromCastState = false
}

struct AppliedVoiceImport: Sendable {
    let recordings: [VoiceAuditionRecord]
    let chosenVoice: VoiceChoice?
    let approvedRecordingID: UUID?
}
