import AppKit
@testable import ConceptStudio
import SwiftUI
import Testing

/// A model that writes over the person's words must leave them one Cmd+Z away.
@MainActor struct ShotWritingUndoTests {
    @MainActor private final class Words {
        var text = "my own words"
        var extras: [String] = []
    }

    @Test func undoBringsBackThePersonsTextAndRedoTheWrittenOne() async throws {
        let words = Words()
        let rewriter = ShotWritingRewriter()
        let host = NSHostingView(rootView: ShotWritingEditor(
            title: "Shot",
            text: Binding(get: { words.text }, set: { words.text = $0 }),
            readOnly: false, rewriter: rewriter
        ))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        var found: NSTextView?
        for _ in 0 ..< 100 where found == nil {
            found = Self.textView(in: host)
            try await Task.sleep(for: .milliseconds(10))
        }
        let editor = try #require(found)

        let replaced = rewriter.replace(
            with: "written by a model", undo: { words.extras.append("undo") }, redo: { words.extras.append("redo") }
        )
        #expect(replaced)
        #expect(words.text == "written by a model")
        // With nothing else being typed in, the editor takes the keyboard so that Cmd+Z reaches it.
        #expect(window.firstResponder === editor)

        // What Edit > Undo sends where the app has no Undo of its own.
        #expect(window.tryToPerform(Selector(("undo:")), with: nil))
        #expect(editor.string == "my own words" && words.text == "my own words")
        #expect(words.extras == ["undo"])
        editor.undoManager?.redo()
        #expect(words.text == "written by a model")
        #expect(words.extras == ["undo", "redo"])

        // The same for what the person types: the saved words follow the ones on screen.
        editor.breakUndoCoalescing()
        editor.insertText(" and mine", replacementRange: NSRange(location: editor.string.count, length: 0))
        #expect(words.text == "written by a model and mine")
        editor.undoManager?.undo()
        #expect(words.text == "written by a model")
    }

    private static func textView(in view: NSView) -> NSTextView? {
        if let editor = view as? NSTextView { return editor }
        return view.subviews.lazy.compactMap { textView(in: $0) }.first
    }
}
