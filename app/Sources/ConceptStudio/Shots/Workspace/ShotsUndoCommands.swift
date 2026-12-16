import AppKit
import SwiftUI

/// The studio session owns Blockout and Edit history. Other workspaces and windows keep the standard Edit commands.
struct ShotsUndoCommands: Commands {
    let session: StudioSession
    @StateObject private var native = ShotsUndoCommandState()

    var body: some Commands {
        if let target = native.activeTarget(for: session) {
            CommandGroup(replacing: .undoRedo) {
                Button("Undo") { native.undo(in: target) }
                    .keyboardShortcut("z", modifiers: .command)
                    .disabled(!native.canUndo(in: target))
                Button("Redo") { native.redo(in: target) }
                    .keyboardShortcut("z", modifiers: [.command, .shift])
                    .disabled(!native.canRedo(in: target))
            }
        }
    }
}

/// Keeps command enablement current as focus and the native field editor's history change.
@MainActor
final class ShotsUndoCommandState: NSObject, ObservableObject {
    private struct NativeHistory: Equatable {
        var window: ObjectIdentifier?
        var owner: ObjectIdentifier?
        var workspace: StudioWorkspace?
        var target: ObjectIdentifier?
        var documentCanUndo: Bool
        var documentCanRedo: Bool
        var editor: ObjectIdentifier?
        var canUndo: Bool
        var canRedo: Bool
    }

    @Published private var history = NativeHistory(
        window: nil, owner: nil, workspace: nil, target: nil,
        documentCanUndo: false, documentCanRedo: false,
        editor: nil, canUndo: false, canRedo: false
    )
    private let currentWindow: () -> NSWindow?

    init(currentWindow: @escaping () -> NSWindow? = { NSApp?.keyWindow }) {
        self.currentWindow = currentWindow
        super.init()
        for name in [
            NSWindow.didUpdateNotification,
            NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification,
            NSText.didBeginEditingNotification,
            NSText.didEndEditingNotification,
            NSText.didChangeNotification,
            NSControl.textDidBeginEditingNotification,
            NSControl.textDidEndEditingNotification,
            NSControl.textDidChangeNotification,
            Notification.Name.NSUndoManagerDidCloseUndoGroup,
            Notification.Name.NSUndoManagerDidUndoChange,
            Notification.Name.NSUndoManagerDidRedoChange,
        ] {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(nativeHistoryChanged(_:)),
                name: name,
                object: nil
            )
        }
        refresh()
    }

    private var editor: NSTextView? {
        currentWindow()?.firstResponder as? NSTextView
    }

    func activeTarget(for session: StudioSession) -> (any StudioUndoTarget)? {
        guard let owner = currentWindow()?.delegate as? WindowCloseGuard.Coordinator,
              owner.session === session else { return nil }
        return session.undoTarget
    }

    func canUndo(in target: any StudioUndoTarget) -> Bool {
        if let editor { return editor.undoManager?.canUndo == true }
        return target.canUndo
    }

    func canRedo(in target: any StudioUndoTarget) -> Bool {
        if let editor { return editor.undoManager?.canRedo == true }
        return target.canRedo
    }

    func undo(in target: any StudioUndoTarget) {
        if let editor { editor.undoManager?.undo() } else { target.undo() }
        refresh()
    }

    func redo(in target: any StudioUndoTarget) {
        if let editor { editor.undoManager?.redo() } else { target.redo() }
        refresh()
    }

    @objc private func nativeHistoryChanged(_ notification: Notification) {
        refresh()
    }

    func refresh() {
        let window = currentWindow()
        let owner = (window?.delegate as? WindowCloseGuard.Coordinator)?.session
        let editor = editor, target = owner?.undoTarget
        let updated = NativeHistory(
            window: window.map(ObjectIdentifier.init),
            owner: owner.map(ObjectIdentifier.init),
            workspace: owner?.workspace,
            target: target.map(ObjectIdentifier.init),
            documentCanUndo: target?.canUndo == true,
            documentCanRedo: target?.canRedo == true,
            editor: editor.map(ObjectIdentifier.init),
            canUndo: editor?.undoManager?.canUndo == true,
            canRedo: editor?.undoManager?.canRedo == true
        )
        if history != updated { history = updated }
    }
}
