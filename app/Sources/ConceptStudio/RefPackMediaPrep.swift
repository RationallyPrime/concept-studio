import AVFoundation
import ConceptCore
import Foundation
import ShotsMedia
import SwiftUI

extension RefPackRole {
    /// Subject and outfit stills benefit from lifting onto plain white before encoding so original
    /// backdrops do not leak into shots. Locations, styles, video, and audio are never cut onto white.
    var supportsWhiteCut: Bool {
        isSubjectRole || self == .outfit
    }

    var cutTargetNoun: String {
        switch self {
        case .character: "character"
        case .subject: "subject"
        case .outfit: "outfit"
        case .item: "item"
        default: "subject"
        }
    }

    /// Short, role-specific RefPack media preparation reminders shown across all build and asset screens.
    var prepGuidance: String {
        switch self {
        case .character:
            "Use solo portraits cut onto white, mixing front, 3/4, and profile angles so head turns hold likeness."
        case .subject:
            "Use clear solo views cut onto white from distinct angles so original backgrounds stay out of shots."
        case .outfit:
            "Show the outfit worn on a person and cut onto white — flat-lays or headless mannequins can leak "
                + "mannequin shapes into shots."
        case .item:
            "Use clean solo views of the object cut onto white without distracting hands or cluttered backgrounds."
        case .location:
            "Keep full, uncut location plates with neutral lighting. Avoid people or clutter you do not want "
                + "repeated in every shot."
        case .style:
            "Choose stills that share the intended palette, texture, and lens look without specific story subjects."
        case .motion, .video:
            "Use a clean clip showing the target motion or performance clearly across the frame."
        case .audio:
            "Start speech or sound right at 0.0 s — trim leading silence so MiniMax H3 locks voice cleanly."
        case .reference:
            "Choose clear, uncluttered reference media showing the target subject."
        }
    }
}

/// Non-blocking visual preflight report shared by Cast & World, ProjectReferenceEditor, and ReferenceAssetSheet.
struct RefPackVisualPrepAudit: Equatable, Sendable {
    let warnings: [String]
    let angleSpread: FaceAngleSpread
    let inspectedCount: Int

    static let empty = Self(
        warnings: [],
        angleSpread: .init(front: 0, threeQuarter: 0, profile: 0, unknown: 0),
        inspectedCount: 0
    )

    /// Evaluates visual prep rules without resizing, modifying, or hard-blocking any file.
    static func inspect(
        _ urls: [URL],
        role: RefPackRole,
        inspectFace: (URL) -> FaceInspection = ReferenceFaceAudit.inspect(for:),
        detectPerson: (URL) -> Bool = ReferenceFaceAudit.detectHumanOrFace(in:)
    ) -> Self {
        let stills = urls.filter { !Sources.isVideo(Sources.suffix(of: $0.lastPathComponent)) }
        guard !stills.isEmpty else { return .empty }
        var warnings: [String] = []
        switch role {
        case .character:
            var angles: [FaceAngleBucket] = []
            for url in stills {
                let result = inspectFace(url)
                if result.faceCount > 1 {
                    warnings.append(
                        "\(url.lastPathComponent) shows \(result.faceCount) faces — solo portraits avoid leaking "
                            + "another person's face into the RefPack."
                    )
                }
                angles.append(result.angle)
            }
            let spread = ReferenceFaceAudit.summarizeAngles(angles)
            if let note = spread.guidanceNote { warnings.append(note) }
            return Self(warnings: warnings, angleSpread: spread, inspectedCount: stills.count)
        case .outfit:
            let hasWearer = stills.contains(where: detectPerson)
            if !hasWearer {
                warnings.append(
                    "No wearer detected in these outfit pictures — outfits shown worn on a person help avoid "
                        + "mannequin or flat-lay leaks. You can still build as-is."
                )
            }
            return Self(warnings: warnings, angleSpread: Self.empty.angleSpread, inspectedCount: stills.count)
        case .location:
            let withPeople = stills.filter(detectPerson).map(\.lastPathComponent)
            if !withPeople.isEmpty {
                let names = withPeople.prefix(3).joined(separator: ", ")
                let suffix = withPeople.count > 3 ? " (+\(withPeople.count - 3) more)" : ""
                warnings.append(
                    "A person appears in \(names)\(suffix) — empty location plates avoid carrying unwanted figures "
                        + "into shots. You can still build as-is."
                )
            }
            return Self(warnings: warnings, angleSpread: Self.empty.angleSpread, inspectedCount: stills.count)
        default:
            return Self(warnings: [], angleSpread: Self.empty.angleSpread, inspectedCount: stills.count)
        }
    }
}

/// Lossless local leading-silence trimmer for RefPack audio clips. Preserves exact sample rate and channels.
enum RefPackAudioTrimmer {
    static let safetyLeadInSeconds = 0.02

    struct TrimResult: Equatable, Sendable {
        let outputURL: URL
        let trimmedSeconds: Double
        let remainingDurationSeconds: Double
    }

    static func trimLeadingSilence(
        from sourceURL: URL,
        to destinationURL: URL? = nil,
        threshold: Float = AudioReferenceAudit.defaultAmplitudeThreshold
    ) throws -> TrimResult {
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }

        let inputFile = try AVAudioFile(forReading: sourceURL)
        let format = inputFile.processingFormat
        let sampleRate = format.sampleRate
        guard sampleRate > 0 else {
            throw StudioError.message("Audio file \(sourceURL.lastPathComponent) has an invalid sample rate.")
        }
        let totalFrames = AVAudioFramePosition(max(0, inputFile.length))
        guard totalFrames > 0 else {
            throw StudioError.message("Audio file \(sourceURL.lastPathComponent) is empty.")
        }
        guard let firstSoundFrame = try findFirstAudibleFrame(in: inputFile, threshold: threshold) else {
            throw StudioError.message(
                "\(sourceURL.lastPathComponent) appears completely silent and cannot be trimmed."
            )
        }
        let leadInFrames = AVAudioFramePosition((safetyLeadInSeconds * sampleRate).rounded())
        let startFrame = max(0, firstSoundFrame - leadInFrames)
        let remainingFrames = totalFrames - startFrame
        guard remainingFrames > 0 else {
            throw StudioError.message("No audible frames remained after trimming \(sourceURL.lastPathComponent).")
        }

        let targetURL = destinationURL ?? defaultTrimmedURL(for: sourceURL)
        try FileManager.default.createDirectory(
            at: targetURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let tempURL = targetURL.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString)-\(targetURL.lastPathComponent)")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let outputSettings = Self.outputSettings(for: inputFile)
        let writtenFrames = try writeTrimmed(
            from: sourceURL,
            skipping: startFrame,
            to: tempURL,
            settings: outputSettings
        )
        guard writtenFrames > 0 else {
            throw StudioError.message("No audible frames remained after trimming \(sourceURL.lastPathComponent).")
        }
        if FileManager.default.fileExists(atPath: targetURL.path) {
            try FileManager.default.removeItem(at: targetURL)
        }
        try FileManager.default.moveItem(at: tempURL, to: targetURL)

        return TrimResult(
            outputURL: targetURL,
            trimmedSeconds: Double(startFrame) / sampleRate,
            remainingDurationSeconds: Double(writtenFrames) / sampleRate
        )
    }

    private static func outputSettings(for inputFile: AVAudioFile) -> [String: Any] {
        let format = inputFile.processingFormat
        let fileSettings = inputFile.fileFormat.settings
        let isPCM = (fileSettings[AVFormatIDKey] as? UInt32) == kAudioFormatLinearPCM
        let sourceBitDepth = fileSettings[AVLinearPCMBitDepthKey] as? Int
        let sourceIsFloat = (fileSettings[AVLinearPCMIsFloatKey] as? Bool) ?? false
        if isPCM, !sourceIsFloat, sourceBitDepth == 16 {
            return [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: format.sampleRate,
                AVNumberOfChannelsKey: Int(format.channelCount),
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
        }
        return [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: Int(format.channelCount),
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
    }

    private static func defaultTrimmedURL(for sourceURL: URL) -> URL {
        let stem = sourceURL.deletingPathExtension().lastPathComponent
        let cleanStem = stem.hasSuffix("-trimmed") ? stem : "\(stem)-trimmed"
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("refpack-trimmed-audio", isDirectory: true)
            .appendingPathComponent("\(cleanStem)-\(UUID().uuidString.prefix(8)).wav")
    }

    private static func findFirstAudibleFrame(
        in file: AVAudioFile,
        threshold: Float
    ) throws -> AVAudioFramePosition? {
        file.framePosition = 0
        let format = file.processingFormat
        let channels = max(1, Int(format.channelCount))
        let chunkFrames: AVAudioFrameCount = 8192
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkFrames) else {
            throw StudioError.message("Could not allocate audio buffer while scanning silence.")
        }
        var scanned: AVAudioFramePosition = 0
        while scanned < file.length {
            let remaining = AVAudioFrameCount(min(AVAudioFramePosition(chunkFrames), file.length - scanned))
            buffer.frameLength = 0
            try file.read(into: buffer, frameCount: remaining)
            let readCount = Int(buffer.frameLength)
            if readCount == 0 { break }
            if let channelData = buffer.floatChannelData {
                for frame in 0 ..< readCount {
                    var peak: Float = 0
                    for channel in 0 ..< channels {
                        peak = max(peak, abs(channelData[channel][frame]))
                    }
                    if peak >= threshold {
                        return scanned + AVAudioFramePosition(frame)
                    }
                }
            }
            scanned += AVAudioFramePosition(readCount)
        }
        return nil
    }

    private static func writeTrimmed(
        from sourceURL: URL,
        skipping startFrame: AVAudioFramePosition,
        to url: URL,
        settings: [String: Any]
    ) throws -> AVAudioFramePosition {
        let reader = try AVAudioFile(forReading: sourceURL)
        let format = reader.processingFormat
        let outputFile = try AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: format.commonFormat,
            interleaved: format.isInterleaved
        )
        let chunkFrames: AVAudioFrameCount = 8192
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkFrames) else {
            throw StudioError.message("Could not allocate audio buffer while trimming.")
        }
        let channels = max(1, Int(format.channelCount))
        var cursor: AVAudioFramePosition = 0
        var written: AVAudioFramePosition = 0
        while reader.framePosition < reader.length {
            buffer.frameLength = 0
            try reader.read(into: buffer, frameCount: chunkFrames)
            let readCount = AVAudioFramePosition(buffer.frameLength)
            if readCount == 0 { break }
            let chunkEnd = cursor + readCount
            if chunkEnd <= startFrame {
                cursor = chunkEnd
                continue
            }
            if cursor >= startFrame {
                try outputFile.write(from: buffer)
                written += readCount
            } else {
                let offset = Int(startFrame - cursor)
                let sliceLength = Int(readCount) - offset
                guard let slice = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sliceLength)),
                      let src = buffer.floatChannelData, let dst = slice.floatChannelData else {
                    throw StudioError.message("Could not slice audio buffer while trimming.")
                }
                slice.frameLength = AVAudioFrameCount(sliceLength)
                for channel in 0 ..< channels {
                    dst[channel].update(from: src[channel].advanced(by: offset), count: sliceLength)
                }
                try outputFile.write(from: slice)
                written += AVAudioFramePosition(sliceLength)
            }
            cursor = chunkEnd
        }
        return written
    }
}

/// Shared non-blocking visual media prep banner used by Cast & World,
/// ProjectReferenceEditor, and ReferenceAssetSheet.
struct RefPackVisualPrepBanner: View {
    let role: RefPackRole
    let urls: [URL]
    var showGuidance = true
    @State private var audit = RefPackVisualPrepAudit.empty

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if showGuidance {
                Text(role.prepGuidance)
                    .font(.caption).foregroundStyle(StudioStyle.supportingText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if role == .character, audit.angleSpread.classifiedTotal > 0 {
                let spread = audit.angleSpread
                let extra = spread.unknown > 0 ? " · Other \(spread.unknown)" : ""
                Text(
                    "Detected face angles: Front \(spread.front) · 3/4 \(spread.threeQuarter) · "
                        + "Profile \(spread.profile)\(extra)"
                )
                .font(.caption).monospacedDigit().foregroundStyle(StudioStyle.supportingText)
            }
            ForEach(audit.warnings, id: \.self) { warning in
                StudioNotice(warning, symbol: "exclamationmark.triangle")
            }
        }
        .task(id: AuditKey(role: role, urls: urls)) {
            guard !urls.isEmpty else { audit = .empty; return }
            let result = await Task.detached(priority: .utility) {
                RefPackVisualPrepAudit.inspect(urls, role: role)
            }.value
            if !Task.isCancelled { audit = result }
        }
    }

    private struct AuditKey: Equatable {
        let role: RefPackRole
        let urls: [URL]
    }
}

/// Shared non-blocking audio prep strip with leading-silence audit and one-click local trim.
struct RefPackAudioPrepBar: View {
    let audioURL: URL?
    var disabled = false
    var onTrimmed: ((URL) -> Void)?

    @State private var audit: AudioReferenceAudit?
    @State private var errorText = ""
    @State private var trimID: UUID?
    @State private var trimTask: Task<Void, Never>?

    private var trimming: Bool {
        trimID != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let audit {
                HStack(spacing: 8) {
                    let secs = String(format: "%.1f", audit.durationSeconds)
                    PrintStateChip(state: .other("\(secs) s · \(audit.estimatedAudioTokens) tok"))
                    if audit.hasLeadingSilenceWarning, onTrimmed != nil {
                        Button(trimming ? "Trimming…" : "Trim leading silence", systemImage: "scissors") {
                            trim()
                        }
                        .controlSize(.small)
                        .disabled(disabled || trimming)
                    }
                }
                if let warning = audit.leadingSilenceWarning {
                    StudioNotice(warning, symbol: "exclamationmark.triangle")
                }
            }
            if !errorText.isEmpty {
                StudioNotice(errorText, symbol: "exclamationmark.triangle")
            }
        }
        .onChange(of: audioURL) { _, _ in
            trimTask?.cancel()
            trimTask = nil
            trimID = nil
        }
        .onDisappear {
            trimTask?.cancel()
            trimTask = nil
            trimID = nil
        }
        .task(id: audioURL) {
            audit = nil
            errorText = ""
            guard let audioURL else { return }
            let result = await Task.detached(priority: .utility) {
                Result { try AudioReferenceAudit.inspect(url: audioURL) }
            }.value
            if !Task.isCancelled {
                switch result {
                case let .success(inspected): audit = inspected
                case let .failure(error): errorText = StudioSession.describe(error)
                }
            }
        }
    }

    private func trim() {
        guard let sourceURL = audioURL, let onTrimmed else { return }
        trimTask?.cancel()
        let operationID = UUID()
        trimID = operationID
        errorText = ""
        trimTask = Task {
            defer {
                if trimID == operationID {
                    trimID = nil
                    trimTask = nil
                }
            }
            do {
                let trimmed = try await Task.detached(priority: .userInitiated) {
                    try RefPackAudioTrimmer.trimLeadingSilence(from: sourceURL)
                }.value
                guard !Task.isCancelled, trimID == operationID, audioURL == sourceURL else {
                    try? FileManager.default.removeItem(at: trimmed.outputURL)
                    return
                }
                onTrimmed(trimmed.outputURL)
            } catch {
                if !Task.isCancelled, trimID == operationID, audioURL == sourceURL {
                    errorText = StudioSession.describe(error)
                }
            }
        }
    }
}
