import AVFoundation
import ConceptCore
import Foundation
import ShotsMedia

/// The character's chosen voice, independent of any specific approved recording.
struct VoiceChoice: Codable, Equatable, Hashable, Sendable {
    var provider: VoiceCastingProvider
    var voiceID: String
    var chosenAt: Date
    var notes: String = ""

    var catalogKey: String {
        VoiceCatalogEntry.key(provider: provider, voiceID: voiceID)
    }

    var label: String {
        "\(provider.displayName) · \(voiceID)"
    }
}

/// One portable voice recording stored inside the production folder alongside full provenance.
struct VoiceAuditionRecord: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var audioRelativePath: String
    var sha256: String
    var provider: VoiceCastingProvider
    var voiceID: String
    var lines: [String]
    var direction: String
    var language: String
    var requestedModel: String
    var returnedModel: String?
    var apiVersion: String
    var endpoint: String?
    var requestID: String?
    var modelTranscript: String?
    var usage: [String: Int]
    var recordedAt: Date
    var audioFormat: VoiceAudioMetadata
    var originalFilename: String?

    var catalogKey: String {
        VoiceCatalogEntry.key(provider: provider, voiceID: voiceID)
    }

    var effectiveModelLabel: String {
        if let returnedModel, !returnedModel.isEmpty, returnedModel != requestedModel {
            return "\(requestedModel) → \(returnedModel)"
        }
        if !requestedModel.isEmpty { return requestedModel }
        return returnedModel ?? "Local recording"
    }

    func source(in project: URL) throws -> URL {
        guard let url = ReferenceAssetPaths.confinedURL(relativePath: audioRelativePath, in: project),
              try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw StudioError.message(
                "The saved voice recording for \(voiceID) is missing from this project. "
                    + "Restore the audio file or import it again."
            )
        }
        return url
    }

    func verifiedSource(in project: URL) throws -> URL {
        let url = try source(in: project)
        guard try RunArtifacts.sha256(of: url) == sha256 else {
            throw StudioError.message(
                "The saved voice recording for \(voiceID) changed on disk. Restore the original audio file."
            )
        }
        return url
    }
}

/// All persisted casting state for one character asset in Cast & World.
struct CharacterVoiceCasting: Codable, Equatable, Sendable {
    var lines: [String] = []
    var direction = ""
    var language = "en"
    /// Chosen voice for this character (stored separately from any specific approved performance).
    var chosenVoice: VoiceChoice?
    /// Specific approved performance recording ID (must belong to `recordings`).
    var approvedRecordingID: UUID?
    /// Per-role persistent shortlist of catalog keys (`"<Provider>:<voiceID>"`).
    var shortlistedVoices: [String] = []
    var recordings: [VoiceAuditionRecord] = []

    var approvedRecording: VoiceAuditionRecord? {
        guard let approvedRecordingID else { return nil }
        return recordings.first { $0.id == approvedRecordingID }
    }

    func isShortlisted(provider: VoiceCastingProvider, voiceID: String) -> Bool {
        shortlistedVoices.contains(VoiceCatalogEntry.key(provider: provider, voiceID: voiceID))
    }

    func isChosen(provider: VoiceCastingProvider, voiceID: String) -> Bool {
        chosenVoice?.provider == provider && chosenVoice?.voiceID == voiceID
    }

    func recordings(for entry: VoiceCatalogEntry) -> [VoiceAuditionRecord] {
        recordings
            .filter { $0.provider == entry.provider && $0.voiceID == entry.voiceID }
            .sorted { $0.recordedAt > $1.recordedAt }
    }

    /// Built-in voices plus any custom/local voices already recorded or chosen for this role.
    func availableVoices() -> [VoiceCatalogEntry] {
        var entries = VoiceCatalog.builtIn
        var seen = Set(entries.map(\.id))
        if let chosen = chosenVoice {
            let entry = VoiceCatalogEntry(provider: chosen.provider, voiceID: chosen.voiceID)
            if seen.insert(entry.id).inserted { entries.insert(entry, at: 0) }
        }
        for key in shortlistedVoices {
            if let entry = VoiceCatalogEntry.parse(key: key), seen.insert(entry.id).inserted {
                entries.insert(entry, at: 0)
            }
        }
        for record in recordings {
            let entry = VoiceCatalogEntry(provider: record.provider, voiceID: record.voiceID)
            if seen.insert(entry.id).inserted { entries.insert(entry, at: 0) }
        }
        return entries
    }
}

enum VoiceAudioInspector {
    static func inspect(data: Data, fileExtension: String) async throws -> VoiceAudioMetadata {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-casting-\(UUID().uuidString).\(fileExtension)")
        defer { try? FileManager.default.removeItem(at: temp) }
        try data.write(to: temp, options: .atomic)
        return try await inspect(url: temp)
    }

    /// Reads format and BS.1770 loudness metadata from any local audio file readable by AVFoundation.
    static func inspect(url: URL) async throws -> VoiceAudioMetadata {
        try Task.checkCancellation()
        let ext = url.pathExtension.isEmpty ? "wav" : url.pathExtension.lowercased()
        let file = try AVAudioFile(forReading: url)
        let asbd = file.fileFormat.streamDescription.pointee
        let sampleRate = Int(asbd.mSampleRate.rounded())
        let channels = max(1, Int(asbd.mChannelsPerFrame))
        let duration = sampleRate > 0 ? Double(file.length) / Double(sampleRate) : 0
        let codec = codecName(for: asbd, fileExtension: ext)

        var lufs: Double?
        var peakDB: Double?
        do {
            let measured = try await SceneLoudness.measure(url: url, target: .minus16)
            lufs = measured.beforeLUFS
            peakDB = measured.beforePeakDB
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Fall through to RMS measurement for clips that AVAssetReader cannot meter.
        }
        try Task.checkCancellation()
        if lufs == nil || peakDB == nil {
            do {
                let fallback = try measureRMSFallback(url: url)
                lufs = lufs ?? fallback.lufs
                peakDB = peakDB ?? fallback.peakDB
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Keep format metadata even if RMS fallback cannot decode the stream.
            }
        }
        try Task.checkCancellation()
        return VoiceAudioMetadata(
            codecName: codec,
            fileExtension: ext,
            sampleRate: sampleRate,
            channels: channels,
            durationSeconds: duration,
            integratedLUFS: lufs,
            peakDBFS: peakDB
        )
    }

    /// Fallback for short (<400 ms) audio clips where BS.1770 gated blocks are empty.
    private static func measureRMSFallback(url: URL) throws -> (lufs: Double?, peakDB: Double?) {
        try Task.checkCancellation()
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else { return (nil, nil) }
        var sumSquares = 0.0
        var sampleCount = 0
        var peak: Float = 0
        while file.framePosition < file.length {
            try Task.checkCancellation()
            buffer.frameLength = 0
            try file.read(into: buffer)
            let frames = Int(buffer.frameLength)
            guard frames > 0, let channels = buffer.floatChannelData else { break }
            let channelCount = Int(format.channelCount)
            for ch in 0 ..< channelCount {
                let ptr = channels[ch]
                for index in 0 ..< frames {
                    let sample = ptr[index]
                    peak = max(peak, abs(sample))
                    sumSquares += Double(sample * sample)
                }
                sampleCount += frames
            }
        }
        guard sampleCount > 0, peak > 0 else { return (nil, nil) }
        let rms = sqrt(sumSquares / Double(sampleCount))
        let lufs = rms > 0 ? -0.691 + 20 * log10(rms) : nil
        let peakDB = 20 * log10(Double(peak))
        return (lufs, peakDB)
    }

    private static func codecName(for asbd: AudioStreamBasicDescription, fileExtension: String) -> String {
        switch asbd.mFormatID {
        case kAudioFormatLinearPCM:
            let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
            let isBig = (asbd.mFormatFlags & kAudioFormatFlagIsBigEndian) != 0
            let endian = isBig ? "be" : "le"
            if isFloat { return "pcm_f\(asbd.mBitsPerChannel)\(endian)" }
            return "pcm_s\(asbd.mBitsPerChannel)\(endian)"
        case kAudioFormatMPEG4AAC: return "aac"
        case kAudioFormatMPEGLayer3: return "mp3"
        case kAudioFormatAppleLossless: return "alac"
        case kAudioFormatFLAC: return "flac"
        default: return fileExtension
        }
    }
}

extension ProductionProject {
    /// One per Character. A voice belongs to the person, whatever they are wearing.
    var characterAssets: [ProductionAsset] {
        entries.map { $0.appearances[0] }.filter { $0.role == .character }
    }

    /// The entry's first appearance holds the voice for all of them.
    func voiceOwner(of asset: ProductionAsset) -> ProductionAsset {
        entry(of: asset)?.appearances[0] ?? asset
    }

    mutating func updateVoiceCasting(
        for assetID: UUID,
        _ mutate: (inout CharacterVoiceCasting) throws -> Void
    ) throws -> ProductionAsset {
        try requireWritable()
        guard var asset = assets.first(where: { $0.id == assetID }) else {
            throw StudioError.message("Choose a character in Cast & World.")
        }
        var casting = asset.voiceCasting ?? CharacterVoiceCasting()
        try mutate(&casting)
        asset.voiceCasting = casting
        try storeAsset(asset)
        return asset
    }

    @discardableResult
    mutating func saveVoiceAuditionScript(
        lines: [String],
        direction: String,
        language: String,
        for assetID: UUID
    ) throws -> ProductionAsset {
        try updateVoiceCasting(for: assetID) { casting in
            casting.lines = lines
            casting.direction = direction
            let trimmedLang = language.trimmingCharacters(in: .whitespacesAndNewlines)
            casting.language = trimmedLang.isEmpty ? "en" : trimmedLang
        }
    }

    @discardableResult
    mutating func toggleVoiceShortlist(
        _ entry: VoiceCatalogEntry,
        for assetID: UUID
    ) throws -> ProductionAsset {
        try updateVoiceCasting(for: assetID) { casting in
            if let index = casting.shortlistedVoices.firstIndex(of: entry.id) {
                casting.shortlistedVoices.remove(at: index)
            } else {
                casting.shortlistedVoices.append(entry.id)
            }
        }
    }

    @discardableResult
    mutating func setChosenVoice(
        _ choice: VoiceChoice?,
        for assetID: UUID
    ) throws -> ProductionAsset {
        try updateVoiceCasting(for: assetID) { casting in
            casting.chosenVoice = choice
        }
    }

    @discardableResult
    mutating func setApprovedVoicePerformance(
        _ recordingID: UUID?,
        for assetID: UUID
    ) throws -> ProductionAsset {
        try updateVoiceCasting(for: assetID) { casting in
            if let recordingID {
                guard casting.recordings.contains(where: { $0.id == recordingID }) else {
                    throw StudioError.message("That recording does not belong to this character.")
                }
            }
            casting.approvedRecordingID = recordingID
        }
    }

    @discardableResult
    mutating func saveVoiceAudition(
        _ result: VoiceAuditionResult,
        as recordingID: UUID = UUID(),
        measuredFormat: VoiceAudioMetadata? = nil,
        keepsScript: Bool = false,
        for assetID: UUID
    ) throws -> VoiceAuditionRecord {
        try requireWritable()
        guard var asset = assets.first(where: { $0.id == assetID }) else {
            throw StudioError.message("Choose a character in Cast & World.")
        }
        let ext = result.audioFormat.fileExtension.isEmpty ? "wav" : result.audioFormat.fileExtension
        let relativePath = "Cast & World/\(asset.id.uuidString)/voices/\(recordingID.uuidString).\(ext)"
        guard let target = ReferenceAssetCatalog.safeRelativeURL(relativePath, base: directory) else {
            throw StudioError.message("The voice recording folder must stay inside this production.")
        }
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        do {
            try result.audioData.write(to: target, options: .atomic)
            let record = VoiceAuditionRecord(
                id: recordingID,
                audioRelativePath: relativePath,
                sha256: result.sha256,
                provider: result.request.provider,
                voiceID: result.request.voiceID,
                lines: result.request.lines,
                // The record says what the lab was sent. The character keeps the direction for other voices.
                direction: result.request.provider.takesDirection ? result.request.direction : "",
                language: result.request.language,
                requestedModel: result.provenance.requestedModel,
                returnedModel: result.provenance.returnedModel,
                apiVersion: result.provenance.apiVersion,
                endpoint: result.provenance.endpoint,
                requestID: result.provenance.requestID,
                modelTranscript: result.provenance.modelTranscript,
                usage: result.provenance.usage,
                recordedAt: result.recordedAt,
                audioFormat: measuredFormat ?? result.audioFormat
            )
            var casting = asset.voiceCasting ?? CharacterVoiceCasting()
            if !keepsScript || casting.lines.isEmpty {
                casting.lines = result.request.lines
                casting.direction = result.request.direction
                casting.language = result.request.language
            }
            casting.recordings.append(record)
            asset.voiceCasting = casting
            try storeAsset(asset, undoable: false)
            return record
        } catch {
            try? FileManager.default.removeItem(at: target)
            throw error
        }
    }

    @discardableResult
    mutating func removeVoiceRecording(
        _ recordingID: UUID,
        from assetID: UUID
    ) throws -> ProductionAsset {
        try requireWritable()
        guard var asset = assets.first(where: { $0.id == assetID }),
              var casting = asset.voiceCasting,
              let index = casting.recordings.firstIndex(where: { $0.id == recordingID }) else {
            throw StudioError.message("Could not find that voice recording.")
        }
        let removed = casting.recordings.remove(at: index)
        if casting.approvedRecordingID == recordingID {
            casting.approvedRecordingID = nil
        }
        asset.voiceCasting = casting
        try storeAsset(asset, undoable: false)
        if let url = ReferenceAssetCatalog.safeRelativeURL(removed.audioRelativePath, base: directory) {
            try? FileManager.default.removeItem(at: url)
        }
        return asset
    }

    func copyVoiceCasting(
        _ source: CharacterVoiceCasting,
        from sourceDirectory: URL,
        toAssetID: UUID,
        written: inout [URL]
    ) throws -> CharacterVoiceCasting {
        var copied = source
        copied.recordings = []
        for record in source.recordings {
            let sourceFile = try record.verifiedSource(in: sourceDirectory)
            let ext = sourceFile.pathExtension.isEmpty ? record.audioFormat.fileExtension : sourceFile.pathExtension
            let relativePath = "Cast & World/\(toAssetID.uuidString)/voices/\(record.id.uuidString).\(ext)"
            guard let target = ReferenceAssetCatalog.safeRelativeURL(relativePath, base: directory) else {
                throw StudioError.message("The voice recording folder must stay inside this production.")
            }
            try FileManager.default.createDirectory(
                at: target.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try FileManager.default.copyItem(at: sourceFile, to: target)
            written.append(target)
            var copyRecord = record
            copyRecord.audioRelativePath = relativePath
            copied.recordings.append(copyRecord)
        }
        return copied
    }
}
