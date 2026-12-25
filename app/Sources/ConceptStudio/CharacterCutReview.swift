import CoreImage
import SwiftUI
import Vision

final class CharacterCutFiles: Sendable {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)

    deinit { try? FileManager.default.removeItem(at: directory) }

    func cut(_ input: ReferenceAssetBuildInput, index: Int) throws -> URL {
        let source = input.fileURL
        let accessed = source.startAccessingSecurityScopedResource()
        defer { if accessed { source.stopAccessingSecurityScopedResource() } }

        let image = try MediaEditor.orientedImage(Data(contentsOf: source))
        let handler = VNImageRequestHandler(cgImage: image)
        let lift = VNGenerateForegroundInstanceMaskRequest()
        try handler.perform([lift])
        guard let observation = lift.results?.first, !observation.allInstances.isEmpty else {
            throw StudioError.message("Apple Vision could not lift a subject from this picture.")
        }
        let buffer = try observation.generateScaledMaskForImage(forInstances: observation.allInstances, from: handler)
        let lifted = CIImage(cvPixelBuffer: buffer)
        guard let mask = CIContext().createCGImage(
            lifted, from: lifted.extent, format: .L8, colorSpace: CGColorSpaceCreateDeviceGray()
        ) else {
            throw StudioError.message("The foreground mask could not be read.")
        }
        let result = try Self.whiteBackground(
            image, subject: mask,
            exclusion: input.maskURL.map { try MediaEditor.orientedImage(Data(contentsOf: $0)) }
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent("\(index + 1).png")
        try MediaEditor.png(result).write(to: destination, options: .atomic)
        return destination
    }

    static func whiteBackground(_ image: CGImage, subject: CGImage, exclusion: CGImage?) throws -> CGImage {
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard let context = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { throw StudioError.message("The cutout could not be created.") }
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(rect)
        context.clip(to: rect, mask: subject)
        if let exclusion { context.clip(to: rect, mask: exclusion) }
        context.draw(image, in: rect)
        guard let result = context.makeImage() else { throw StudioError.message("The cutout could not be rendered.") }
        return result
    }
}

struct ApprovedCharacterCuts: Sendable {
    let storage: CharacterCutFiles
    var files: [URL: URL] = [:]
    private(set) var originals: Set<URL> = []

    mutating func decide(_ source: URL, cut: URL?) {
        files[source] = cut
        if cut == nil { originals.insert(source) } else { originals.remove(source) }
    }
}

struct CharacterCutToggle: View {
    var role: RefPackRole = .character
    @Binding var isOn: Bool

    var body: some View {
        Toggle("Cut \(role.cutTargetNoun) pictures onto white on this Mac", isOn: $isOn)
        Text("Review each cutout next to its original before the build.")
            .font(.callout).foregroundStyle(StudioStyle.supportingText)
    }
}

struct CharacterCutReview: View {
    var role: RefPackRole = .character
    let onFinish: (ApprovedCharacterCuts) -> Void

    /// Fixed when the review opens, so a caller's list changing under the open sheet cannot move it.
    @State private var inputs: [ReferenceAssetBuildInput]
    @Environment(\.dismiss) private var dismiss
    @State private var cuts = ApprovedCharacterCuts(storage: CharacterCutFiles())
    @State private var index = 0
    @State private var preview: URL?
    @State private var errorText = ""

    init(
        role: RefPackRole = .character,
        inputs: [ReferenceAssetBuildInput],
        onFinish: @escaping (ApprovedCharacterCuts) -> Void
    ) {
        self.role = role
        _inputs = State(initialValue: inputs)
        self.onFinish = onFinish
    }

    var body: some View {
        if inputs.indices.contains(index) {
            review(inputs[index])
        } else {
            ContentUnavailableView("No pictures to review", systemImage: "photo")
                .padding(24).frame(width: 720)
                .task { dismiss() }
        }
    }

    private func review(_ input: ReferenceAssetBuildInput) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Review \(role.cutTargetNoun) cutout \(index + 1) of \(inputs.count)")
                .font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Text(input.sampleID).foregroundStyle(StudioStyle.supportingText)
            HStack(alignment: .top, spacing: 16) {
                picture("Original", url: input.fileURL)
                picture("On white", url: preview)
            }
            if !errorText.isEmpty { StudioNotice(errorText, symbol: "exclamationmark.triangle") }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Use original") { advance(input: input, cut: nil) }
                Button("Approve cutout") { advance(input: input, cut: preview) }
                    .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint).disabled(preview == nil)
            }
        }
        .padding(24).frame(width: 720)
        .task(id: index) { await prepare(input: input, index: index) }
    }

    private func picture(_ label: String, url: URL?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.headline)
            ZStack {
                Rectangle().fill(.white)
                if let url {
                    PhotoView(url: url, fill: false).id(url)
                } else if errorText.isEmpty {
                    ProgressView("Lifting subject…")
                } else {
                    Text("Cutout unavailable").foregroundStyle(.black)
                }
            }
            .frame(height: 300).clipped()
        }
        .frame(maxWidth: .infinity)
    }

    private func prepare(input: ReferenceAssetBuildInput, index: Int) async {
        let storage = cuts.storage
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try storage.cut(input, index: index)
            }.value
            if !Task.isCancelled { preview = result }
        } catch {
            if !Task.isCancelled { errorText = StudioSession.describe(error) }
        }
    }

    private func advance(input: ReferenceAssetBuildInput, cut: URL?) {
        cuts.decide(input.fileURL, cut: cut)
        if index + 1 == inputs.count {
            onFinish(cuts)
            dismiss()
        } else {
            preview = nil
            errorText = ""
            index += 1
        }
    }
}
