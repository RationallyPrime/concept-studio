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

    static func address(of image: String) -> String {
        prefix + image
    }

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
        let captions = project.images.map { caption($0, from: sink) }
        return try ReplyRoom.reply { room in
            let captions = try room.keep(captions, address: \.address)
            return Listing(
                set: id, name: project.directory.lastPathComponent, captions: captions, leftOut: room.leftOut
            )
        }
    }

    /// The captions that say the words.
    func find(_ words: String) throws -> String {
        var corpus = SearchCorpus()
        let name = project.directory.lastPathComponent
        corpus.add(captions: SetFacts(project: project).captions(), set: name, adapter: nil)
        return try SearchReply.json(corpus, find: words)
    }

    /// The picture, or a clip's frames: the ones asked for, or a sheet of them from the whole clip.
    func look(at address: String, show: [Int]?) async throws -> [ContentBlock] {
        let image = try image(at: address), show = show ?? []
        guard Sources.isVideo(Sources.suffix(of: image.id)) else {
            guard show.allSatisfy({ $0 == 0 }) else {
                throw StudioError.message("This is one picture. Leave out show, or ask for 0.")
            }
            guard case let .image(data, type) = try await StudioAssistant.thumbnail(image.url, maxPixels: 1024) else {
                return []
            }
            return [.image(data, mimeType: type)]
        }
        if !show.isEmpty {
            let times = try await MediaEditor.videoTimeline(url: image.url).times
            let found = try await TakeStills.read(image.url, times: times, show)
            var content: [ContentBlock] = [.text("This clip has \(found.frameCount) frames, numbered from 0.")]
            for still in found.stills {
                content += [.text("Frame \(still.frame)"), .image(still.jpeg, mimeType: "image/jpeg")]
            }
            return content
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
        // Another app may already have saved over it, so the version is the one of the words written here.
        let version = SavedCaption(text: text, isFinal: false).version
        return try AgentReply.result(Saved(address: address, version: version, was: before.text))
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
            address: Self.address(of: image.id),
            kind: Sources.isVideo(Sources.suffix(of: image.id)) ? "clip" : "picture",
            text: saved.text, version: saved.version, final: saved.isFinal, editedByHand: isEditedByHand(image)
        )
    }
}
