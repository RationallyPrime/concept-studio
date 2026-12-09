import AppKit
import SwiftUI

/// A plain-text editor with display-only cast and adapter marks, including on macOS 15.
struct ShotWritingEditor: NSViewRepresentable {
    let title: String
    @Binding var text: String
    let readOnly: Bool
    var names: [String] = []
    var triggers: [String] = []

    func field(height: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: 6)
        return frame(height: height)
            .clipShape(shape)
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
        guard !editor.hasMarkedText() else { return }
        if editor.string != text {
            editor.string = text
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

        init(_ field: ShotWritingEditor) {
            self.field = field
        }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView, editor.isEditable,
                  !editor.hasMarkedText() else { return }
            if !field.names.isEmpty || !field.triggers.isEmpty { field.highlight(editor) }
            if editor.string != field.text { field.text = editor.string }
        }
    }
}
