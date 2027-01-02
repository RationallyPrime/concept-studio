import ConceptCore
import CoreGraphics
import Foundation
import ShotsMedia

/// Improve prompt…: a model rewrites a picture direction after looking at the pictures it is about.
enum PicturePrompt {
    /// One picture the direction is about, with what to call it.
    struct Reference: Sendable, Equatable {
        let label: String
        let picture: UserContent
    }

    struct Request: Sendable, Equatable {
        var pictures: [Reference]
        /// What the model that makes the picture needs from its prompt.
        var guide: String
    }

    /// Longest side of a picture sent to be described: larger than for advice, because clothes and props matter.
    static let pictureSide = 768

    static func reference(_ png: Data, label: String) throws -> Reference {
        try Reference(label: label, picture: StudioAssistant.thumbnail(png, name: label, maxPixels: pictureSide))
    }

    /// The pictures of the picture sheet in order, with the person's red marks drawn on the first.
    static func references(_ sources: [PictureSource], markup: Data?) throws -> [Reference] {
        try sources.enumerated().map { index, source in
            var png = try source.input().png
            var label = "Picture \(index + 1)"
            if index == 0, let markup {
                png = try marked(png, with: markup)
                label += ", with red marks drawn over the area to change"
            }
            return try reference(png, label: label)
        }
    }

    static func guide(for recipe: PictureRecipe, marked: Bool) throws -> String {
        let name = recipe.model == .banana ? "NanoBanana" : "Sunburst"
        guard let file = Bundle.module.url(forResource: name, withExtension: "md") else {
            throw StudioError.message("The picture prompting guide is missing.")
        }
        let rules = try String(contentsOf: file, encoding: .utf8)
        let marks = marked
            ? " The red marks on Picture 1 show where to edit. They are not part of the picture."
            : ""
        return "Write for \(recipe.model.title). The frame is \(recipe.shape.rawValue). Number the pictures as their "
            + "labels do.\(marks) Use this guide.\n\n\(rules)"
    }

    static func h3ImageGuide(width: Int, height: Int, editing: Bool) throws -> String {
        let cast = editing
            ? "<Picture 1> is the picture being edited. Say what changes and what stays."
            : "Studio puts a line describing each chosen person and thing in front of your prompt and numbers them "
            + "there, so don't define or number subjects yourself. Call them what the direction and the picture labels "
            + "call them."
        return try "Write for MiniMax H3 Image. The frame is \(width) × \(height). \(cast) Where the guide below asks "
            + "for more detail than “concise”, follow the guide.\n\n" + H3ImagePromptGuide.text(editing: editing)
    }

    private static func marked(_ picture: Data, with markup: Data) throws -> Data {
        let base = try MediaEditor.orientedImage(picture), marks = try MediaEditor.orientedImage(markup)
        let frame = CGRect(x: 0, y: 0, width: base.width, height: base.height)
        guard let context = CGContext(
            data: nil, width: base.width, height: base.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw StudioError.message("Cannot prepare the marked picture.") }
        context.draw(base, in: frame)
        context.draw(marks, in: frame)
        guard let result = context.makeImage() else { throw StudioError.message("Cannot prepare the marked picture.") }
        return try MediaEditor.png(result)
    }
}

@MainActor
extension StudioSession {
    func improvedPicturePrompt(
        _ direction: String, about request: PicturePrompt.Request, film: ProductionProject? = nil,
        transport: any HTTPStreamingTransport = URLSessionTransport()
    ) async throws -> String {
        var subject: [UserContent] = [.text(direction)]
        for reference in request.pictures {
            subject += [.text(reference.label + ":"), reference.picture]
        }
        return try await ask(
            .improvePicturePrompt, about: subject, adding: request.guide, for: .text(), film: film,
            transport: transport
        ).output.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Asks with what `request` gathers now, and refuses the answer if the pictures, their order, their marks or the
    /// model changed while it was being written.
    func improvedPicturePrompt(
        _ direction: String, gathering request: @MainActor () async throws -> PicturePrompt.Request,
        film: ProductionProject? = nil, transport: any HTTPStreamingTransport = URLSessionTransport()
    ) async throws -> String {
        let asked = try await request()
        let rewrite = try await improvedPicturePrompt(direction, about: asked, film: film, transport: transport)
        guard await (try? request()) == asked else {
            throw StudioError.message(
                "The pictures or settings changed while the direction was being rewritten, so it was left as it is."
            )
        }
        return rewrite
    }
}
