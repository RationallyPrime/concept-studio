import ConceptCore
import Foundation
import UniformTypeIdentifiers

/// Visual evidence for one original clip, for a model that takes no video; the training target, profile and sidecar
/// ID remain the clip's.
struct ClipFrameSheet: Sendable {
    let jpeg: Data
    let duration: Double
    let frameTimes: [Double]
    let hasAudio: Bool

    var content: [UserContent] {
        let times = frameTimes.enumerated().map { "\($0.offset + 1): \(Self.timestamp($0.element)) s" }
            .joined(separator: ", ")
        let audio = hasAudio
            ? "The clip has an audio track, but it was not transmitted or inspected. Do not invent speech, sound, "
            + "music or silence. Follow the project's audio-training policy; "
            + "unavailable audio is not evidence of silence."
            : "The selected clip has no audio track (confirmed from the file). Both H3 audio fields can be N/A."
        return [
            .text("""
            This is ONE video training target represented by \(frameTimes.count) sampled frames in a single sheet, \
            not independent photographs. The selected clip lasts \(Self.timestamp(duration)) seconds. Read numbered \
            frames left to right, then top to bottom; each header labels the frame directly below it. \
            Actual clip-relative sample times: \(times).
            Describe changes supported by this ordered sequence in the project's clip profile, producing one caption \
            for the clip. Do not describe the sheet, its numbers or layout in the caption. Sample times are not exact \
            cut times. Do not invent action between samples, unseen events or precise transition times. \
            Describe the visible sequence of object and camera movement, including changes in position and scale \
            and intervals without movement; do not insert unseen intermediate states. \(audio)
            """),
            .image(data: jpeg, mediaType: "image/jpeg"),
        ]
    }

    /// How every model that can't watch a clip is shown one.
    static let stills: ClipStills = { data, mediaType in
        try await ClipFrameSheet.prepare(data: data, mediaType: mediaType).content
    }

    /// Nine frames retain the measured motion through 24 seconds; longer clips use sixteen observations.
    static func defaultFrameCount(duration: Double) -> Int {
        duration <= 24 ? 9 : 16
    }

    /// An explicit count supports paired measurement without changing the project's settings.
    static func prepare(
        data: Data, mediaType: String, frameCount: Int? = nil,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) async throws -> ClipFrameSheet {
        if let frameCount, ![9, 16].contains(frameCount) {
            throw StudioError.message("Choose nine or sixteen clip frames.")
        }
        guard let type = UTType(mimeType: mediaType), type.conforms(to: .movie),
              let suffix = type.preferredFilenameExtension else {
            throw StudioError.message("This clip format cannot be turned into still frames.")
        }
        try Task.checkCancellation()
        let file = temporaryDirectory.appendingPathComponent("conceptstudio-clip-\(UUID().uuidString).\(suffix)")
        defer { try? FileManager.default.removeItem(at: file) }
        try data.write(to: file, options: .atomic)
        try Task.checkCancellation()
        let info = try await MediaEditor.videoInfo(url: file)
        let frameCount = frameCount ?? defaultFrameCount(duration: info.duration)
        let frames = try await MediaEditor.frames(url: file, count: frameCount)
        try Task.checkCancellation()
        let tiles = frames.enumerated().map { (
            image: $0.element.image,
            label: "\($0.offset + 1) · \(timestamp($0.element.seconds)) s"
        ) }
        let jpeg = try NumberedContactSheet.jpeg(tiles, columns: frameCount == 9 ? 3 : 4)
        try Task.checkCancellation()
        return ClipFrameSheet(
            jpeg: jpeg,
            duration: info.duration,
            frameTimes: frames.map(\.seconds),
            hasAudio: info.hasAudio
        )
    }

    private static func timestamp(_ seconds: Double) -> String {
        String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), seconds)
    }
}
