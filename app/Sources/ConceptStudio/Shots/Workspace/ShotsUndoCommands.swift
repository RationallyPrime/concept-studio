import AppKit
import SwiftUI

/// Film screens share the film's Undo, and a loose Blockout has its own. Other workspaces and windows keep the standard
/// Edit commands.
struct ShotsUndoCommands: Commands {
    let session: StudioSession
    @StateObject private var native = ShotsUndoCommandState()

    var body: some Commands {
        if let target = native.activeTarget(for: session) {
            CommandGroup(replacing: .undoRedo) {
                Button(native.undoTitle(in: target)) { native.undo(in: target) }
                    .keyboardShortcut("z", modifiers: .command)
                    .disabled(!native.canUndo(in: target))
                Button(native.redoTitle(in: target)) { native.redo(in: target) }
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
        var undoName: String?
        var redoName: String?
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

    /// The field being typed in, whose own Undo comes first. One with nothing of its own to undo or redo lets the
    /// film's through, so that a change made for you in the field you are in can still be taken back.
    private var editor: NSTextView? {
        guard let editor = currentWindow()?.firstResponder as? NSTextView,
              let typing = editor.undoManager, typing.canUndo || typing.canRedo else { return nil }
        return editor
    }

    func undoTitle(in target: any StudioUndoTarget) -> String {
        guard editor == nil, let name = target.undoName else { return "Undo" }
        return "Undo " + name
    }

    func redoTitle(in target: any StudioUndoTarget) -> String {
        guard editor == nil, let name = target.redoName else { return "Redo" }
        return "Redo " + name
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
            undoName: target?.undoName,
            redoName: target?.redoName,
            editor: editor.map(ObjectIdentifier.init),
            canUndo: editor?.undoManager?.canUndo == true,
            canRedo: editor?.undoManager?.canRedo == true
        )
        if history != updated { history = updated }
    }
}
