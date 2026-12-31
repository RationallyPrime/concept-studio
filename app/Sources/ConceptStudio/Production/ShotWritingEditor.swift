import AppKit
import SwiftUI

/// A plain-text editor with display-only cast and adapter marks, including on macOS 15.
struct ShotWritingEditor: NSViewRepresentable {
    let title: String
    @Binding var text: String
    let readOnly: Bool
    var names: [String] = []
    var triggers: [String] = []
    /// Lets a model's writing replace this text as a step the editor can undo.
    var rewriter: ShotWritingRewriter?
    var placeholder = ""

    func field(height: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: 6)
        return frame(height: height)
            .clipShape(shape)
            .overlay(alignment: .topLeading) {
                if text.isEmpty, !placeholder.isEmpty {
                    Text(placeholder).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.vertical, 8)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .overlay { shape.strokeBorder(.separator).allowsHitTesting(false) }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        if let editor = scroll.documentView as? NSTextView {
            editor.isRichText = false
            editor.allowsUndo = true
            editor.font = .preferredFont(forTextStyle: .body)
            editor.textContainerInset = NSSize(width: 5, height: 8)
            editor.setAccessibilityLabel(title)
            editor.delegate = context.coordinator
            context.coordinator.editor = editor
        }
        scroll.borderType = .noBorder
        scroll.autohidesScrollers = true
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? NSTextView else { return }
        let previous = context.coordinator.field
        context.coordinator.field = self
        editor.isEditable = !readOnly && context.environment.isEnabled
        rewriter?.editor = editor
        guard !editor.hasMarkedText() else { return }
        if editor.string != text {
            editor.string = text
            // The steps to undo describe the text that was just swapped out.
            context.coordinator.history.removeAllActions()
            highlight(editor)
        } else if previous.names != names || previous.triggers != triggers {
            highlight(editor)
        }
    }

    private func highlight(_ editor: NSTextView) {
        guard let storage = editor.textStorage else { return }
        let font = NSFont.preferredFont(forTextStyle: .body)
        let base: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.textColor]
        let bold = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
        let content = storage.string
        storage.beginEditing()
        storage.setAttributes(base, range: NSRange(location: 0, length: storage.length))
        for word in Set(names + triggers) where !word.isEmpty {
            var attributes: [NSAttributedString.Key: Any] = [.font: bold]
            if triggers.contains(word) {
                attributes[.backgroundColor] = NSColor(InstantPrint.triggerMark)
                attributes[.foregroundColor] = NSColor(InstantPrint.ink)
            }
            for match in content.ranges(of: word) {
                storage.addAttributes(attributes, range: NSRange(match, in: content))
            }
        }
        storage.endEditing()
        editor.typingAttributes = base
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var field: ShotWritingEditor
        /// This editor's own, so its steps go when it does.
        let history = UndoManager()
        weak var editor: NSTextView?

        init(_ field: ShotWritingEditor) {
            self.field = field
            super.init()
            // A text view can undo and redo without reporting a change, so the history is asked instead.
            for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
                NotificationCenter.default.addObserver(
                    self, selector: #selector(historyStepped), name: name, object: history
                )
            }
        }

        func undoManager(for _: NSTextView) -> UndoManager? {
            history
        }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            keep(editor)
        }

        @objc private func historyStepped() {
            if let editor { keep(editor) }
        }

        private func keep(_ editor: NSTextView) {
            guard editor.isEditable, !editor.hasMarkedText() else { return }
            if !field.names.isEmpty || !field.triggers.isEmpty { field.highlight(editor) }
            if editor.string != field.text { field.text = editor.string }
        }
    }
}

/// Replaces a `ShotWritingEditor`'s text as one step of that editor's Undo, for text a model wrote over the
/// person's. Cmd+Z in the editor then brings theirs back.
@MainActor final class ShotWritingRewriter {
    fileprivate weak var editor: NSTextView?

    /// Puts the cursor in the editor, so that Cmd+Z after the writing reaches it and nothing else.
    func focus() {
        guard let editor else { return }
        editor.window?.makeFirstResponder(editor)
    }

    /// `undo` and `redo` carry along whatever else the new text changed. False when no editor is on screen; the
    /// caller then sets the text itself.
    @discardableResult
    func replace(
        with text: String,
        undo: (@MainActor () -> Void)? = nil,
        redo: (@MainActor () -> Void)? = nil
    ) -> Bool {
        guard let editor, let window = editor.window, let storage = editor.textStorage,
              let history = editor.undoManager, !editor.hasMarkedText() else { return false }
        let editable = editor.isEditable
        editor.isEditable = true
        defer { editor.isEditable = editable }
        editor.breakUndoCoalescing()
        history.beginUndoGrouping()
        defer { history.endUndoGrouping() }
        // Registered before the text changes, so that Undo runs it after the old text is back.
        if let undo, let redo { register(undo, then: redo, in: history) }
        let whole = NSRange(location: 0, length: storage.length)
        guard editor.shouldChangeText(in: whole, replacementString: text) else { return false }
        storage.replaceCharacters(in: whole, with: NSAttributedString(
            string: text, attributes: editor.typingAttributes
        ))
        editor.didChangeText()
        editor.breakUndoCoalescing()
        if !(window.firstResponder is NSTextView) { window.makeFirstResponder(editor) }
        return true
    }

    private func register(
        _ step: @escaping @MainActor () -> Void,
        then inverse: @escaping @MainActor () -> Void,
        in history: UndoManager
    ) {
        history.registerUndo(withTarget: self) { rewriter in
            MainActor.assumeIsolated {
                step()
                rewriter.register(inverse, then: step, in: history)
            }
        }
    }
}
