import ConceptCore
import Foundation

/// Portable JSON sidecar & bundle import/export for voice casting recordings and metadata.
enum VoiceCastingTransfer {
    struct ImportDefaults: Sendable {
        var provider: VoiceCastingProvider = .local
        var voiceID = ""
        var lines: [String] = []
        var direction = ""
        var language = "en"
    }

    // MARK: - Export

    @discardableResult
    static func exportRecording(
        _ record: VoiceAuditionRecord,
        asset: ProductionAsset,
        productionName: String,
        from projectDirectory: URL,
        to destinationFolder: URL
    ) throws -> (audioURL: URL, metadataURL: URL) {
        let source = try record.verifiedSource(in: projectDirectory)
        let ext = source.pathExtension.isEmpty ? record.audioFormat.fileExtension : source.pathExtension
        let stem = uniqueStem(
            base: "\(sanitizeFilename(asset.name)) - \(sanitizeFilename(record.voiceID))",
            extensions: [ext, "json"],
            in: destinationFolder
        )
        let audioTarget = destinationFolder.appendingPathComponent("\(stem).\(ext)")
        let jsonTarget = destinationFolder.appendingPathComponent("\(stem).json")
        try FileManager.default.createDirectory(at: destinationFolder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source, to: audioTarget)
        let payload = makeExportedRecording(
            record,
            asset: asset,
            productionName: productionName,
            audioFilename: audioTarget.lastPathComponent
        )
        try writePrettyJSON(payload, to: jsonTarget)
        return (audioTarget, jsonTarget)
    }

    @discardableResult
    static func exportRoleBundle(
        asset: ProductionAsset,
        productionName: String,
        from projectDirectory: URL,
        to destinationFolder: URL
    ) throws -> URL {
        let casting = asset.voiceCasting ?? CharacterVoiceCasting()
        try FileManager.default.createDirectory(at: destinationFolder, withIntermediateDirectories: true)
        var entries: [ExportedVoiceRecording] = []
        for record in casting.recordings {
            let exported = try exportRecording(
                record,
                asset: asset,
                productionName: productionName,
                from: projectDirectory,
                to: destinationFolder
            )
            entries.append(makeExportedRecording(
                record,
                asset: asset,
                productionName: productionName,
                audioFilename: exported.audioURL.lastPathComponent
            ))
        }
        let chosen = casting.chosenVoice.map { choice in
            ExportedVoiceChoice(
                provider: choice.provider.rawValue,
                voiceID: choice.voiceID,
                chosenUTC: isoString(choice.chosenAt),
                notes: choice.notes
            )
        }
        let bundle = ExportedVoiceRoleBundle(
            production: productionName,
            character: asset.name,
            role: asset.name,
            recordedAt: isoString(Date()),
            chosenVoice: chosen,
            approvedRecordingID: casting.approvedRecordingID?.uuidString,
            shortlistedVoices: casting.shortlistedVoices,
            cast: entries
        )
        let stem = uniqueStem(
            base: "\(sanitizeFilename(asset.name)) - Voice cast",
            extensions: ["json"],
            in: destinationFolder
        )
        let bundleURL = destinationFolder.appendingPathComponent("\(stem).json")
        try writePrettyJSON(bundle, to: bundleURL)
        return bundleURL
    }

    // MARK: - Prepare (async, no project mutation) & Apply (synchronous against live project)

    static func prepareLocalAudio(
        audioURL: URL,
        metadataURL: URL? = nil,
        defaults: ImportDefaults = ImportDefaults()
    ) async throws -> PreparedVoiceImport {
        try Task.checkCancellation()
        let accessed = audioURL.startAccessingSecurityScopedResource()
        defer { if accessed { audioURL.stopAccessingSecurityScopedResource() } }
        let values = try audioURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw StudioError.message("Choose an audio file to import.")
        }
        let metadata: ParsedMetadata? = if let metadataURL {
            try parseSidecarMetadata(at: metadataURL)
        } else if let sibling = siblingJSON(for: audioURL) {
            try? parseSidecarMetadata(at: sibling)
        } else {
            nil
        }
        let prepared = try await prepareAudio(audioURL: audioURL, metadata: metadata, defaults: defaults)
        return PreparedVoiceImport(recordings: [prepared])
    }

    static func prepareJSON(
        jsonURL: URL,
        roleName: String,
        defaults: ImportDefaults = ImportDefaults(),
        grantedAudioByPath: [String: URL] = [:]
    ) async throws -> PreparedVoiceImport {
        try Task.checkCancellation()
        let accessed = jsonURL.startAccessingSecurityScopedResource()
        defer { if accessed { jsonURL.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: jsonURL)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw StudioError.message("The selected JSON file is not a valid voice casting record.")
        }
        let folder = jsonURL.deletingLastPathComponent()
        if let castArray = root["cast"] as? [[String: Any]] {
            return try await prepareBundle(
                castArray,
                bundleRoot: root,
                folder: folder,
                roleName: roleName,
                defaults: defaults,
                grantedAudioByPath: grantedAudioByPath
            )
        }
        let meta = ParsedMetadata(dictionary: root)
        let audioURL = try resolveAudioFile(
            for: meta,
            fallbackStem: jsonURL.deletingPathExtension().lastPathComponent,
            in: folder,
            grantedAudioByPath: grantedAudioByPath
        )
        let prepared = try await prepareAudio(audioURL: audioURL, metadata: meta, defaults: defaults)
        return PreparedVoiceImport(recordings: [prepared])
    }

    /// Recordings aren't a step of Undo, so neither are the choices that arrive with them.
    @discardableResult
    static func apply(
        _ prepared: PreparedVoiceImport, to project: inout ProductionProject, assetID: UUID
    ) throws -> AppliedVoiceImport {
        try project.history.save(nil) { _ in try record(prepared, in: &project, assetID: assetID) }
    }

    private static func record(
        _ prepared: PreparedVoiceImport, in project: inout ProductionProject, assetID: UUID
    ) throws -> AppliedVoiceImport {
        try project.requireWritable()
        var savedRecords: [VoiceAuditionRecord] = []
        var approvedID: UUID?
        var fallbackCastID: UUID?

        for item in prepared.recordings {
            var record = try project.saveVoiceAudition(
                item.result,
                measuredFormat: item.measuredFormat,
                for: assetID
            )
            record.originalFilename = item.originalFilename
            _ = try project.updateVoiceCasting(for: assetID) { casting in
                if let index = casting.recordings.firstIndex(where: { $0.id == record.id }) {
                    casting.recordings[index].originalFilename = item.originalFilename
                }
            }
            savedRecords.append(record)
            if item.state?.lowercased() == "shortlisted" {
                let entry = VoiceCatalogEntry(provider: record.provider, voiceID: record.voiceID)
                if project.assets.first(where: { $0.id == assetID })?.voiceCasting?
                    .isShortlisted(provider: record.provider, voiceID: record.voiceID) != true {
                    try project.toggleVoiceShortlist(entry, for: assetID)
                }
            }
            if let expectedApproved = prepared.approvedExportedID,
               let exportedID = item.exportedRecordingID,
               expectedApproved.caseInsensitiveCompare(exportedID) == .orderedSame {
                approvedID = record.id
            }
            if fallbackCastID == nil, item.state?.lowercased() == "cast" {
                fallbackCastID = record.id
            }
        }

        let resolvedApprovedID = approvedID ?? (prepared.restoresApprovedFromCastState ? fallbackCastID : nil)
        let shouldUpdateDecisions = !prepared.shortlistedVoices.isEmpty
            || prepared.chosenVoice != nil
            || resolvedApprovedID != nil
        if shouldUpdateDecisions {
            _ = try project.updateVoiceCasting(for: assetID) { casting in
                for key in prepared.shortlistedVoices where !casting.shortlistedVoices.contains(key) {
                    casting.shortlistedVoices.append(key)
                }
                if let chosen = prepared.chosenVoice {
                    casting.chosenVoice = chosen
                }
                if let resolvedApprovedID {
                    casting.approvedRecordingID = resolvedApprovedID
                }
            }
        }
        return AppliedVoiceImport(
            recordings: savedRecords,
            chosenVoice: prepared.chosenVoice,
            approvedRecordingID: resolvedApprovedID
        )
    }

    // MARK: - Convenience wrappers

    @discardableResult
    static func importLocalAudio(
        audioURL: URL,
        metadataURL: URL? = nil,
        defaults: ImportDefaults = ImportDefaults(),
        into project: inout ProductionProject,
        assetID: UUID
    ) async throws -> VoiceAuditionRecord {
        try project.requireWritable()
        let prepared = try await prepareLocalAudio(audioURL: audioURL, metadataURL: metadataURL, defaults: defaults)
        try Task.checkCancellation()
        let applied = try apply(prepared, to: &project, assetID: assetID)
        guard let first = applied.recordings.first else {
            throw StudioError.message("No voice recording was imported.")
        }
        return first
    }

    @discardableResult
    static func importJSON(
        jsonURL: URL,
        defaults: ImportDefaults = ImportDefaults(),
        into project: inout ProductionProject,
        assetID: UUID
    ) async throws -> [VoiceAuditionRecord] {
        try project.requireWritable()
        guard let asset = project.assets.first(where: { $0.id == assetID }) else {
            throw StudioError.message("Choose a character in Cast & World.")
        }
        let prepared = try await prepareJSON(jsonURL: jsonURL, roleName: asset.name, defaults: defaults)
        try Task.checkCancellation()
        return try apply(prepared, to: &project, assetID: assetID).recordings
    }
}

private extension VoiceCastingTransfer {
    struct ParsedMetadata {
        let recordingID: String?
        let provider: VoiceCastingProvider?
        let voiceID: String?
        let role: String?
        let character: String?
        let lines: [String]?
        let direction: String?
        let language: String?
        let requestedModel: String?
        let returnedModel: String?
        let apiVersion: String?
        let endpoint: String?
        let requestID: String?
        let modelTranscript: String?
        let usage: [String: Int]
        let recordedAt: Date?
        let expectedSHA256: String?
        let audioFilename: String?
        let state: String?

        init(dictionary: [String: Any]) {
            recordingID = dictionary["recording_id"] as? String
            provider = (dictionary["provider"] as? String).map(VoiceCastingProvider.parse)
            voiceID = (dictionary["voice_id"] as? String) ?? (dictionary["voice"] as? String)
            role = dictionary["role"] as? String
            character = dictionary["character"] as? String
            lines = dictionary["lines"] as? [String]
            direction = dictionary["direction"] as? String
            language = dictionary["language"] as? String
            requestedModel = (dictionary["requested_model"] as? String) ?? (dictionary["model"] as? String)
            returnedModel = (dictionary["returned_model"] as? String) ?? (dictionary["reported_model"] as? String)
            apiVersion = dictionary["api_version"] as? String
            endpoint = dictionary["endpoint"] as? String
            requestID = dictionary["request_id"] as? String
            modelTranscript = dictionary["model_transcript"] as? String
            recordedAt = (dictionary["recorded_utc"] as? String).flatMap(VoiceCastingTransfer.parseISO)
            expectedSHA256 = dictionary["sha256"] as? String
            audioFilename = (dictionary["master"] as? String) ?? (dictionary["audio_file"] as? String)
            state = dictionary["state"] as? String
            var flattened: [String: Int] = [:]
            if let rawUsage = dictionary["usage"] as? [String: Any] {
                for (key, value) in rawUsage {
                    if let number = value as? Int { flattened[key] = number }
                }
            }
            usage = flattened
        }
    }

    static func prepareBundle(
        _ entries: [[String: Any]],
        bundleRoot: [String: Any],
        folder: URL,
        roleName: String,
        defaults: ImportDefaults,
        grantedAudioByPath: [String: URL]
    ) async throws -> PreparedVoiceImport {
        let parsed = entries.map(ParsedMetadata.init(dictionary:))
        let roleMatches = parsed.filter { entry in
            [entry.character, entry.role].compactMap(\.self).contains {
                $0.caseInsensitiveCompare(roleName) == .orderedSame
            }
        }
        let selected = roleMatches.isEmpty ? parsed : roleMatches
        let chosenVoice = parseChosenVoice(bundleRoot["chosen_voice"])
        let shortlisted = (bundleRoot["shortlisted_voices"] as? [String]) ?? []
        let approvedExportedID = (bundleRoot["approved_recording_id"] as? String)?.nilIfEmpty

        guard !selected.isEmpty || chosenVoice != nil || !shortlisted.isEmpty else {
            throw StudioError.message("No voice recordings or casting decisions were found in this file.")
        }

        var preparedRecordings: [PreparedVoiceRecording] = []
        for entry in selected {
            try Task.checkCancellation()
            let audioURL = try resolveAudioFile(
                for: entry,
                fallbackStem: nil,
                in: folder,
                grantedAudioByPath: grantedAudioByPath
            )
            try await preparedRecordings.append(prepareAudio(
                audioURL: audioURL,
                metadata: entry,
                defaults: defaults
            ))
        }
        return PreparedVoiceImport(
            recordings: preparedRecordings,
            chosenVoice: chosenVoice,
            approvedExportedID: approvedExportedID,
            shortlistedVoices: shortlisted,
            restoresApprovedFromCastState: true
        )
    }

    static func parseChosenVoice(_ raw: Any?) -> VoiceChoice? {
        guard let dict = raw as? [String: Any],
              let providerRaw = dict["provider"] as? String,
              let voiceID = ((dict["voice_id"] as? String) ?? (dict["voice"] as? String))?.nilIfEmpty else {
            return nil
        }
        let chosenAt = (dict["chosen_utc"] as? String).flatMap(parseISO) ?? Date()
        let notes = (dict["notes"] as? String) ?? ""
        return VoiceChoice(
            provider: VoiceCastingProvider.parse(providerRaw),
            voiceID: voiceID,
            chosenAt: chosenAt,
            notes: notes
        )
    }

    static func prepareAudio(
        audioURL: URL,
        metadata: ParsedMetadata?,
        defaults: ImportDefaults
    ) async throws -> PreparedVoiceRecording {
        try Task.checkCancellation()
        let accessed = audioURL.startAccessingSecurityScopedResource()
        defer { if accessed { audioURL.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: audioURL)
        guard !data.isEmpty else { throw StudioError.message("The selected audio file is empty.") }
        let digest = try RunArtifacts.sha256(of: audioURL)
        if let expected = metadata?.expectedSHA256?.trimmingCharacters(in: .whitespacesAndNewlines),
           !expected.isEmpty, expected.lowercased() != digest.lowercased() {
            throw StudioError.message(
                "The audio file’s digest does not match its metadata sidecar. Restore the matching recording."
            )
        }
        let format = try await VoiceAudioInspector.inspect(url: audioURL)
        try Task.checkCancellation()
        let provider = metadata?.provider ?? defaults.provider
        let fallbackVoice = defaults.voiceID.trimmingCharacters(in: .whitespacesAndNewlines)
        let voiceID = metadata?.voiceID?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? fallbackVoice.nilIfEmpty
            ?? audioURL.deletingPathExtension().lastPathComponent
        let lines = metadata?.lines?.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            ?? defaults.lines
        let direction = metadata?.direction ?? defaults.direction
        let language = metadata?.language?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? defaults.language.nilIfEmpty ?? "en"
        let requestedModel = metadata?.requestedModel ?? provider.requestedModel ?? "local-import"
        let apiVersion = metadata?.apiVersion ?? provider.apiVersion ?? "local"

        let result = VoiceAuditionResult(
            audioData: data,
            sha256: digest,
            request: VoiceAuditionRequest(
                provider: provider,
                voiceID: voiceID,
                lines: lines,
                direction: direction,
                language: language,
                requestedModel: requestedModel
            ),
            provenance: VoiceAuditionProvenance(
                requestedModel: requestedModel,
                returnedModel: metadata?.returnedModel,
                apiVersion: apiVersion,
                endpoint: metadata?.endpoint ?? provider.endpointName,
                requestID: metadata?.requestID,
                modelTranscript: metadata?.modelTranscript,
                usage: metadata?.usage ?? [:]
            ),
            recordedAt: metadata?.recordedAt ?? Date(),
            audioFormat: format
        )
        return PreparedVoiceRecording(
            result: result,
            measuredFormat: format,
            originalFilename: audioURL.lastPathComponent,
            exportedRecordingID: metadata?.recordingID,
            state: metadata?.state
        )
    }

    static func resolveAudioFile(
        for metadata: ParsedMetadata,
        fallbackStem: String?,
        in folder: URL,
        grantedAudioByPath: [String: URL] = [:]
    ) throws -> URL {
        if let filename = metadata.audioFilename?.trimmingCharacters(in: .whitespacesAndNewlines), !filename.isEmpty {
            let expectedPath = folder.appendingPathComponent(filename).resolvingSymlinksInPath().standardizedFileURL
                .path
            if let granted = grantedAudioByPath[expectedPath] { return granted }
            guard let candidate = ReferenceAssetPaths.confinedURL(relativePath: filename, in: folder) else {
                throw StudioError
                    .message("The referenced audio file “\(filename)” is missing beside the metadata file.")
            }
            return candidate
        }
        if let stem = fallbackStem {
            for ext in ["wav", "m4a", "mp3", "aiff", "aif", "flac", "caf"] {
                let candidate = folder.appendingPathComponent("\(stem).\(ext)")
                let expectedPath = candidate.resolvingSymlinksInPath().standardizedFileURL.path
                if let granted = grantedAudioByPath[expectedPath] { return granted }
                if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            }
        }
        throw StudioError.message("Could not find the audio recording beside the selected metadata file.")
    }

    static func siblingJSON(for audioURL: URL) -> URL? {
        let candidate = audioURL.deletingPathExtension().appendingPathExtension("json")
        return FileManager.default.isReadableFile(atPath: candidate.path) ? candidate : nil
    }

    static func parseSidecarMetadata(at url: URL) throws -> ParsedMetadata? {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        guard let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return ParsedMetadata(dictionary: dict)
    }

    static func makeExportedRecording(
        _ record: VoiceAuditionRecord,
        asset: ProductionAsset,
        productionName: String,
        audioFilename: String
    ) -> ExportedVoiceRecording {
        let casting = asset.voiceCasting
        let state = if casting?.approvedRecordingID == record.id {
            "cast"
        } else if casting?.isShortlisted(provider: record.provider, voiceID: record.voiceID) == true {
            "shortlisted"
        } else {
            "audition"
        }
        return ExportedVoiceRecording(
            recordingID: record.id.uuidString,
            model: record.requestedModel,
            reportedModel: record.returnedModel,
            apiVersion: record.apiVersion,
            endpoint: record.endpoint,
            requestID: record.requestID,
            provider: record.provider.rawValue,
            voice: record.voiceID,
            voiceID: record.voiceID,
            role: asset.name,
            character: asset.name,
            lines: record.lines,
            direction: record.direction,
            language: record.language,
            recordedUTC: isoString(record.recordedAt),
            sha256: record.sha256,
            audio: ExportedVoiceAudio(
                codecName: record.audioFormat.codecName,
                fileExtension: record.audioFormat.fileExtension,
                sampleRate: record.audioFormat.sampleRate,
                channels: record.audioFormat.channels,
                duration: record.audioFormat.durationSeconds,
                integratedLUFS: record.audioFormat.integratedLUFS,
                peakDBFS: record.audioFormat.peakDBFS
            ),
            state: state,
            production: productionName,
            audioFile: audioFilename,
            modelTranscript: record.modelTranscript,
            usage: record.usage.isEmpty ? nil : record.usage
        )
    }

    static func writePrettyJSON(_ value: some Encodable, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(value)
        try AtomicFile.write(data, to: url)
    }

    static func uniqueStem(base: String, extensions: [String], in folder: URL) -> String {
        let clean = base.isEmpty ? "voice-recording" : base
        func collides(_ candidate: String) -> Bool {
            extensions.contains { ext in
                FileManager.default.fileExists(atPath: folder.appendingPathComponent("\(candidate).\(ext)").path)
            }
        }
        if !collides(clean) { return clean }
        var index = 2
        while collides("\(clean) (\(index))") {
            index += 1
        }
        return "\(clean) (\(index))"
    }

    static func sanitizeFilename(_ name: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        return name
            .components(separatedBy: forbidden)
            .joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isoString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    static func parseISO(_ text: String) -> Date? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let parsed = withFractional.date(from: text) { return parsed }
        return ISO8601DateFormatter().date(from: text)
    }
}

private extension String {
    var nilIfEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
