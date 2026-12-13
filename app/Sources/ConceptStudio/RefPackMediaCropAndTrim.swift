import AVFoundation
import AVKit
import CoreGraphics
import ShotsMedia
import SwiftUI
import Vision

// MARK: - Local Face Detection for Crop Framing

extension ReferenceFaceAudit {
    /// Returns Vision normalized (bottom-left origin) face bounding boxes sorted left-to-right.
    static func detectedFaceBoxes(in image: CGImage) -> [CGRect] {
        let request = VNDetectFaceRectanglesRequest()
        request.revision = VNDetectFaceRectanglesRequestRevision3
        let handler = VNImageRequestHandler(cgImage: image, orientation: .up)
        guard (try? handler.perform([request])) != nil,
              let results = request.results else { return [] }
        return results.map(\.boundingBox).sorted { $0.minX < $1.minX }
    }
}

// MARK: - Native-Resolution Picture Crop Sheet

/// Native-resolution interactive crop sheet for Cast & World reference pictures. Never rescales pixels.
struct RefPackPictureCropSheet: View {
    let pictureName: String
    let imageURL: URL
    let session: StudioSession
    let project: ProductionProject
    let asset: ProductionAsset
    @State private var draft: PictureSource?
    let role: RefPackRole
    let onApply: (_ rectangle: CGRect, _ recutAfter: Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var image: CGImage?
    @State private var faceBoxes: [CGRect] = []
    @State private var rectangle = CGRect(x: 0, y: 0, width: 1, height: 1)
    @State private var errorText = ""

    private var isWholeImage: Bool {
        rectangle.minX <= 0.0005 && rectangle.minY <= 0.0005
            && rectangle.width >= 0.9995 && rectangle.height >= 0.9995
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Crop reference picture")
                .font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Text(pictureName).foregroundStyle(StudioStyle.supportingText).lineLimit(1)
            if let image {
                InteractivePhotoCrop(image: image, rectangle: $rectangle)
                    .frame(height: 320)
                cropToolbar(for: image)
                cropSliders
            } else if !errorText.isEmpty {
                StudioNotice(errorText, symbol: "exclamationmark.triangle")
            } else {
                ProgressView("Loading picture…").frame(maxWidth: .infinity, minHeight: 240)
            }
            if role.supportsWhiteCut {
                Text("Cropping keeps native pixels without scaling and clears any older cutout for this picture.")
                    .font(.caption).foregroundStyle(StudioStyle.supportingText)
            } else {
                Text("Cropping keeps native pixels without scaling.")
                    .font(.caption).foregroundStyle(StudioStyle.supportingText)
            }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Edit crop with AI…") {
                    do {
                        draft = try PictureSource(
                            png: MediaEditor.cropped(Data(contentsOf: imageURL), rectangle: rectangle),
                            name: pictureName
                        )
                    } catch { errorText = StudioSession.describe(error) }
                }
                .disabled(image == nil)
                .sheet(item: $draft) { input in
                    CastPictureSheet(session: session, project: project, asset: asset, inputs: [input])
                }
                if role.supportsWhiteCut {
                    Button("Apply crop") {
                        onApply(rectangle, false)
                        dismiss()
                    }
                    .disabled(image == nil || isWholeImage)
                    Button("Crop & cut onto white…") {
                        onApply(rectangle, true)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                    .disabled(image == nil || isWholeImage)
                } else {
                    Button("Apply crop") {
                        onApply(rectangle, false)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                    .disabled(image == nil || isWholeImage)
                }
            }
        }
        .padding(24)
        .frame(width: 680)
        .task(id: imageURL) { await loadImage() }
    }

    private func cropToolbar(for image: CGImage) -> some View {
        let croppedWidth = max(1, Int((rectangle.width * Double(image.width)).rounded()))
        let croppedHeight = max(1, Int((rectangle.height * Double(image.height)).rounded()))
        return HStack(spacing: 10) {
            Button("Whole image") { rectangle = CGRect(x: 0, y: 0, width: 1, height: 1) }
                .disabled(isWholeImage)
            if role == .character, !faceBoxes.isEmpty {
                ForEach(Array(faceBoxes.enumerated()), id: \.offset) { index, box in
                    Button(faceBoxes.count == 1 ? "Frame face" : "Face \(index + 1)") {
                        rectangle = MediaEditor.suggestedCrop(face: box)
                    }
                    .controlSize(.small)
                }
            }
            Spacer()
            Text("\(croppedWidth) × \(croppedHeight) px (native)")
                .font(.caption).monospacedDigit().foregroundStyle(StudioStyle.supportingText)
        }
    }

    private var cropSliders: some View {
        VStack(alignment: .leading, spacing: 6) {
            cropSlider("Left", keyPath: \.origin.x, range: 0 ... (1 - InteractivePhotoCrop.minimumFraction))
            cropSlider("Top", keyPath: \.origin.y, range: 0 ... (1 - InteractivePhotoCrop.minimumFraction))
            cropSlider("Width", keyPath: \.size.width, range: InteractivePhotoCrop.sizeRange(after: rectangle.minX))
            cropSlider("Height", keyPath: \.size.height, range: InteractivePhotoCrop.sizeRange(after: rectangle.minY))
        }
    }

    private func cropSlider(
        _ label: String,
        keyPath: WritableKeyPath<CGRect, CGFloat>,
        range: ClosedRange<CGFloat>
    ) -> some View {
        HStack {
            Text(label).font(.caption).frame(width: 52, alignment: .leading)
            Slider(value: Binding(
                get: { rectangle[keyPath: keyPath] },
                set: { newValue in
                    rectangle[keyPath: keyPath] = newValue
                    let maxW = max(InteractivePhotoCrop.minimumFraction, 1 - rectangle.minX)
                    let maxH = max(InteractivePhotoCrop.minimumFraction, 1 - rectangle.minY)
                    rectangle.size.width = min(max(rectangle.size.width, InteractivePhotoCrop.minimumFraction), maxW)
                    rectangle.size.height = min(max(rectangle.size.height, InteractivePhotoCrop.minimumFraction), maxH)
                }
            ), in: range)
        }
    }

    private func loadImage() async {
        let url = imageURL
        let detectFaces = role == .character
        do {
            let loaded: (CGImage, [CGRect]) = try await Task.detached(priority: .userInitiated) {
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                let cgImage = try MediaEditor.orientedImage(Data(contentsOf: url))
                let boxes = detectFaces ? ReferenceFaceAudit.detectedFaceBoxes(in: cgImage) : []
                return (cgImage, boxes)
            }.value
            if !Task.isCancelled {
                image = loaded.0
                faceBoxes = loaded.1
            }
        } catch {
            if !Task.isCancelled { errorText = StudioSession.describe(error) }
        }
    }
}

// MARK: - Native-Resolution Local Video Trimmer

/// Trims a video reference clip locally at native resolution without scaling or changing aspect ratio.
enum RefPackVideoTrimmer {
    static let minimumDurationSeconds = 0.5

    struct TrimResult: Equatable, Sendable {
        let outputURL: URL
        let durationSeconds: Double
        let width: Int
        let height: Int
    }

    static func trim(
        from sourceURL: URL,
        startSeconds: Double,
        endSeconds: Double,
        to destinationURL: URL? = nil
    ) async throws -> TrimResult {
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }

        let info = try await MediaEditor.videoInfo(url: sourceURL)
        guard startSeconds.isFinite, endSeconds.isFinite,
              startSeconds >= 0, endSeconds <= info.duration + 0.05 else {
            throw StudioError.message("Trim bounds must stay within \(sourceURL.lastPathComponent).")
        }
        let clampedEnd = min(endSeconds, info.duration)
        guard clampedEnd - startSeconds >= minimumDurationSeconds else {
            throw StudioError.message(
                "Keep at least \(String(format: "%.1f", minimumDurationSeconds)) s in the trimmed video clip."
            )
        }

        let targetURL = destinationURL ?? defaultTrimmedURL(for: sourceURL)
        try FileManager.default.createDirectory(
            at: targetURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let tempURL = targetURL.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString)-\(targetURL.lastPathComponent)")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let asset = AVURLAsset(url: sourceURL)
        guard let export = AVAssetExportSession(
            asset: asset,
            presetName: AVAssetExportPresetHighestQuality
        ) else {
            throw StudioError.message("Could not create a local video trim session for \(sourceURL.lastPathComponent).")
        }
        // Intentionally leave `videoComposition` unset so native resolution and orientation stay intact.
        export.timeRange = CMTimeRange(
            start: CMTime(seconds: startSeconds, preferredTimescale: 600),
            end: CMTime(seconds: clampedEnd, preferredTimescale: 600)
        )
        try await export.export(to: tempURL, as: .mp4)
        try Task.checkCancellation()

        let exportedInfo = try await MediaEditor.videoInfo(url: tempURL)
        if FileManager.default.fileExists(atPath: targetURL.path) {
            try FileManager.default.removeItem(at: targetURL)
        }
        try FileManager.default.moveItem(at: tempURL, to: targetURL)
        return TrimResult(
            outputURL: targetURL,
            durationSeconds: exportedInfo.duration,
            width: exportedInfo.width,
            height: exportedInfo.height
        )
    }

    private static func defaultTrimmedURL(for sourceURL: URL) -> URL {
        let stem = sourceURL.deletingPathExtension().lastPathComponent
        let cleanStem = stem.hasSuffix("-trimmed") ? stem : "\(stem)-trimmed"
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("refpack-trimmed-video", isDirectory: true)
            .appendingPathComponent("\(cleanStem)-\(UUID().uuidString.prefix(8)).mp4")
    }
}

/// Interactive native-resolution trim sheet for video/motion RefPack clips.
struct RefPackVideoTrimSheet: View {
    let videoURL: URL
    let onTrimmed: (URL) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var info: VideoInfo?
    @State private var frames: [MediaFrame] = []
    @State private var player: AVPlayer?
    @State private var startSeconds: Double = 0
    @State private var endSeconds: Double = 0
    @State private var trimOperationID: UUID?
    @State private var trimTask: Task<Void, Never>?
    @State private var errorText = ""

    private var trimming: Bool {
        trimOperationID != nil
    }

    private var canTrim: Bool {
        guard let info else { return false }
        return info.duration > RefPackVideoTrimmer.minimumDurationSeconds + 0.05
    }

    private var isFullClip: Bool {
        guard let info else { return true }
        return startSeconds <= 0.02 && endSeconds >= info.duration - 0.02
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Trim video clip")
                .font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Text(videoURL.lastPathComponent).foregroundStyle(StudioStyle.supportingText).lineLimit(1)
            if let info {
                if let player {
                    VideoPlayer(player: player).frame(height: 260)
                }
                if !frames.isEmpty { filmstrip(duration: info.duration) }
                if canTrim {
                    rangeControls(duration: info.duration, info: info)
                } else {
                    StudioNotice("This clip is shorter than 0.5 s and cannot be trimmed further.")
                }
            } else if !errorText.isEmpty {
                StudioNotice(errorText, symbol: "exclamationmark.triangle")
            } else {
                ProgressView("Loading video…").frame(maxWidth: .infinity, minHeight: 240)
            }
            if !errorText.isEmpty, info != nil {
                StudioNotice(errorText, symbol: "exclamationmark.triangle")
            }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                if info != nil {
                    Button("Full clip") {
                        guard let info else { return }
                        startSeconds = 0
                        endSeconds = info.duration
                        seek(to: 0)
                    }
                    .disabled(isFullClip || trimming)
                }
                Spacer()
                if trimming { ProgressView().controlSize(.small) }
                Button(trimming ? "Trimming…" : "Trim clip") { applyTrim() }
                    .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                    .disabled(info == nil || !canTrim || isFullClip || trimming)
            }
        }
        .padding(24)
        .frame(width: 680)
        .task(id: videoURL) { await loadVideo() }
        .onDisappear {
            trimTask?.cancel()
            trimTask = nil
            trimOperationID = nil
            player?.pause()
            player?.replaceCurrentItem(with: nil)
            player = nil
        }
    }

    private func filmstrip(duration: Double) -> some View {
        let startFrac = duration > 0 ? min(1, max(0, startSeconds / duration)) : 0
        let endFrac = duration > 0 ? min(1, max(startFrac, endSeconds / duration)) : 1
        return GeometryReader { geo in
            ZStack(alignment: .leading) {
                HStack(spacing: 2) {
                    ForEach(frames) { frame in
                        Image(decorative: frame.image, scale: 1)
                            .resizable().scaledToFill()
                            .frame(maxWidth: .infinity, maxHeight: 54).clipped()
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 4))
                Rectangle()
                    .fill(.clear)
                    .overlay {
                        RoundedRectangle(cornerRadius: 4)
                            .strokeBorder(StudioStyle.actionTint, lineWidth: 2)
                    }
                    .frame(width: max(4, (endFrac - startFrac) * geo.size.width), height: 54)
                    .offset(x: startFrac * geo.size.width)
            }
        }
        .frame(height: 54)
    }

    private func rangeControls(duration: Double, info: VideoInfo) -> some View {
        let minDur = min(RefPackVideoTrimmer.minimumDurationSeconds, duration)
        let selected = max(0, endSeconds - startSeconds)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(
                    String(
                        format: "Selected %.2f s of %.2f s · %d × %d native (no scaling)",
                        selected, duration, info.width, info.height
                    )
                )
                .font(.caption).monospacedDigit().foregroundStyle(StudioStyle.supportingText)
                Spacer()
                Text(String(format: "%.2f s – %.2f s", startSeconds, endSeconds))
                    .font(.caption).monospacedDigit().foregroundStyle(StudioStyle.supportingText)
            }
            HStack {
                Text("Start").font(.caption).frame(width: 44, alignment: .leading)
                Slider(value: Binding(
                    get: { startSeconds },
                    set: { value in
                        startSeconds = min(value, max(0, endSeconds - minDur))
                        seek(to: startSeconds)
                    }
                ), in: 0 ... max(0, duration - minDur))
            }
            HStack {
                Text("End").font(.caption).frame(width: 44, alignment: .leading)
                Slider(value: Binding(
                    get: { endSeconds },
                    set: { value in
                        endSeconds = max(value, min(duration, startSeconds + minDur))
                        seek(to: endSeconds)
                    }
                ), in: min(minDur, duration) ... max(minDur, duration))
            }
        }
    }

    private func seek(to seconds: Double) {
        player?.pause()
        player?.seek(
            to: CMTime(seconds: seconds, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        )
    }

    private func loadVideo() async {
        let url = videoURL
        do {
            let loadedInfo = try await MediaEditor.videoInfo(url: url)
            let loadedFrames = await (try? MediaEditor.frames(url: url, count: 6)) ?? []
            guard !Task.isCancelled else { return }
            info = loadedInfo
            frames = loadedFrames
            startSeconds = 0
            endSeconds = loadedInfo.duration
            player = AVPlayer(url: url)
        } catch {
            if !Task.isCancelled { errorText = StudioSession.describe(error) }
        }
    }

    private func applyTrim() {
        let sourceURL = videoURL
        let start = startSeconds
        let end = endSeconds
        let operationID = UUID()
        trimTask?.cancel()
        trimOperationID = operationID
        errorText = ""
        trimTask = Task {
            defer {
                if trimOperationID == operationID {
                    trimOperationID = nil
                    trimTask = nil
                }
            }
            do {
                let result = try await RefPackVideoTrimmer.trim(
                    from: sourceURL, startSeconds: start, endSeconds: end
                )
                guard !Task.isCancelled, trimOperationID == operationID else {
                    try? FileManager.default.removeItem(at: result.outputURL)
                    return
                }
                onTrimmed(result.outputURL)
                dismiss()
            } catch {
                if !Task.isCancelled, trimOperationID == operationID {
                    errorText = StudioSession.describe(error)
                }
            }
        }
    }
}
