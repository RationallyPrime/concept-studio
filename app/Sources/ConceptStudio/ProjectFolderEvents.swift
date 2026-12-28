import AppKit

/// Opens project folders sent to a running app, such as Finder's Open With or a drop on the Dock icon.
/// SwiftUI would close and reopen the window for each one, and closing the last window quits Studio.
/// A folder that launches the app still goes through `application(_:open:)`.
extension StudioAppDelegate {
    func applicationDidFinishLaunching(_: Notification) {
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(openFolders(_:replyEvent:)),
            forEventClass: AEEventClass(kCoreEventClass), andEventID: AEEventID(kAEOpenDocuments)
        )
    }

    @objc func openFolders(_ event: NSAppleEventDescriptor, replyEvent _: NSAppleEventDescriptor) {
        guard let files = event.paramDescriptor(forKeyword: keyDirectObject)?.coerce(toDescriptorType: typeAEList)
        else { return }
        application(NSApplication.shared, open: (0 ..< files.numberOfItems).compactMap {
            files.atIndex($0 + 1)?.fileURLValue
        })
    }
}
