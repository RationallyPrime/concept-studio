import ConceptCore
import Foundation
import MCP
import UniformTypeIdentifiers

/// A training set as an agent reads it: its pictures and clips with their captions.
struct TrainingSet {
    let project: StudioProject

    private struct Caption: Encodable {
        let address: String
        let kind: String
        let text: String
        let version: String
        /// Written or approved by a person. Caption runs leave it alone.
        let final: Bool
        /// The director changed the words and did not mark them final.
        let editedByHand: Bool
    }

    private struct Listing: Encodable {
        let set: String
        let name: String
        let captions: [Caption]
        let leftOut: [String]
    }

    private struct Saved: Encodable {
        var saved = true
        let address: String
        let version: String
        /// What the caption said before. Captions have no Undo, so this is how to put it back.
        let was: String
    }

    private static let prefix = "captions/"

    /// Opening a set in the window tidies its job file. Reading one here writes nothing.
    static func open(_ folder: URL) async throws -> Self {
        var project = try await StudioProject(
            directory: folder, job: Job.load(contentsOf: folder.appendingPathComponent("job.yaml")),
            images: StudioProject.loadImages(in: folder.appendingPathComponent("images"))
        )
        project.mediaState = ProjectMediaState.load(in: folder)
        return Self(project: project)
    }

    func read(id: String, at address: String?) throws -> String {
        let sink = try SidecarSink(directory: project.imagesDirectory)
        if let address {
            return try AgentReply.json(caption(image(at: address), from: sink))
        }
        var room = ReplyRoom()
        let captions = try room.keep(project.images.map { caption($0, from: sink) }, address: \.address)
        return try AgentReply.json(Listing(
            set: id, name: project.directory.lastPathComponent, captions: captions, leftOut: room.leftOut
        ))
    }

    /// The picture, or a sheet of still frames from a clip.
    func look(at address: String) async throws -> [ContentBlock] {
        let image = try image(at: address)
        guard Sources.isVideo(Sources.suffix(of: image.id)) else {
            guard case let .image(data, type) = try await StudioAssistant.thumbnail(image.url, maxPixels: 1024) else {
                return []
            }
            return [.image(data, mimeType: type)]
        }
        let type = UTType(filenameExtension: image.url.pathExtension)?.preferredMIMEType ?? "video/mp4"
        let sheet = try await ClipFrameSheet.prepare(data: Data(contentsOf: image.url), mediaType: type)
        return sheet.content.map { part in
            switch part {
            case let .text(text): .text(text)
            case let .image(data, type), let .video(data, type), let .audio(data, type):
                .image(data, mimeType: type)
            }
        }
    }

    /// A caption the director marked final or edited by hand holds their words, and an app never overwrites it.
    /// Captions have no Undo. What an app writes is neither.
    func save(_ text: String, at address: String, basedOn version: String, by app: String?)
        async throws -> CallTool.Result {
        let image = try image(at: address)
        let sink = try SidecarSink(directory: project.imagesDirectory)
        let before = sink.saved(image.id)
        guard !before.isFinal, !isEditedByHand(image) else {
            return try AgentReply.refusal(.init(
                why: "The director marked this caption final or edited it by hand, so only they can change it, in "
                    + "Studio. Nothing was saved.",
                address: address, version: before.version, now: before.text
            ))
        }
        do {
            try await StudioProject.writeCaption(
                id: image.id, text: text, final: false, imagesDirectory: project.imagesDirectory,
                skill: project.skillName, profile: project.job.profile, basedOn: version,
                by: app ?? "a connected app"
            )
        } catch let conflict as CaptionConflict {
            return try AgentReply.refusal(.init(
                why: "This caption has changed since you read it, so nothing was saved.", address: address,
                version: conflict.current.version, now: conflict.current.text
            ))
        }
        return try AgentReply.result(Saved(
            address: address, version: sink.saved(image.id).version, was: before.text
        ))
    }

    private func image(at address: String) throws -> ProjectImage {
        guard address.hasPrefix(Self.prefix),
              let image = project.images.first(where: { $0.id == address.dropFirst(Self.prefix.count) }) else {
            throw StudioError.message(
                "This set has nothing at “\(address)”. Use an address that read gave you, such as captions/<file>."
            )
        }
        return image
    }

    private func isEditedByHand(_ image: ProjectImage) -> Bool {
        project.mediaState.editedCaptions.contains(image.id)
    }

    private func caption(_ image: ProjectImage, from sink: SidecarSink) -> Caption {
        let saved = sink.saved(image.id)
        return Caption(
            address: Self.prefix + image.id,
            kind: Sources.isVideo(Sources.suffix(of: image.id)) ? "clip" : "picture",
            text: saved.text, version: saved.version, final: saved.isFinal, editedByHand: isEditedByHand(image)
        )
    }
}
