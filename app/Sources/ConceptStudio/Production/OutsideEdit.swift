import Foundation

/// A cut saved by another process running this app: a Terminal command, or a connected AI app. Studio's own window
/// keeps the cut it has on screen, so it has to be told.
enum OutsideEdit {
    static let saved = Notification.Name("is.conceptstudio.cut-saved")

    /// The sandbox allows a name and an object here and refuses a payload.
    static func announce(_ project: UUID) {
        DistributedNotificationCenter.default().postNotificationName(
            saved, object: project.uuidString, userInfo: nil, deliverImmediately: true
        )
    }
}

extension StudioSession {
    func followOutsideEdit(_ notification: Notification) {
        guard let production, notification.object as? String == production.id.uuidString else { return }
        outsideEdits += 1
    }
}
