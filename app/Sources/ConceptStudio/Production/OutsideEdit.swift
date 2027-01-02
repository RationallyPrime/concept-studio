import ConceptCore
import CryptoKit
import Foundation

/// A film or a caption saved by another process running this app: a Terminal command, or a connected AI app. Studio's
/// own window
/// keeps what it has on screen, so it has to be told.
enum OutsideEdit {
    static let saved = Notification.Name("is.conceptstudio.cut-saved")
    static let captionsSaved = Notification.Name("is.conceptstudio.captions-saved")
    /// True in a copy of the app that Terminal or an AI app started. Set once, before it does anything.
    nonisolated(unsafe) static var isOutside = false

    /// The sandbox allows a name and an object here and refuses a payload.
    static func announceIfOutside(_ film: URL) {
        struct Record: Decodable { let projectID: UUID }
        guard isOutside, let data = try? Data(contentsOf: ProjectFolderKind.production.recordURL(in: film)),
              let record = try? JSONDecoder().decode(Record.self, from: data) else { return }
        DistributedNotificationCenter.default().postNotificationName(
            saved, object: record.projectID.uuidString, userInfo: nil, deliverImmediately: true
        )
    }

    /// Every app on the Mac can hear these, so the folder is named by a digest of its path.
    static func announceCaptions(in folder: URL) {
        guard isOutside else { return }
        DistributedNotificationCenter.default().postNotificationName(
            captionsSaved, object: name(of: folder), userInfo: nil, deliverImmediately: true
        )
    }

    static func name(of folder: URL) -> String {
        let path = folder.resolvingSymlinksInPath().standardizedFileURL.path
        return SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

extension StudioSession {
    func followOutsideEdit(_ notification: Notification) {
        guard let production, notification.object as? String == production.id.uuidString else { return }
        followFilm()
    }

    /// Shows captions saved by another copy of Studio. A draft stays, and saving it says that the caption is newer.
    func followOutsideCaptions(_ notification: Notification) {
        guard let project, notification.object as? String == OutsideEdit.name(of: project.imagesDirectory),
              let sink = try? SidecarSink(directory: project.imagesDirectory) else { return }
        for image in project.images where !runPendingIDs.contains(image.id) {
            let saved = sink.saved(image.id)
            guard saved != image.savedCaption else { continue }
            self.project?.applySavedCaption(id: image.id, text: saved.text, final: saved.isFinal)
        }
    }
}
