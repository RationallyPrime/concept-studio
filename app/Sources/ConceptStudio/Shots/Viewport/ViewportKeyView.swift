import AppKit

/// An overlay that can hold the keyboard for the viewport. It leaves keys alone while text is being edited or
/// another control has them.
class ViewportKeyView: NSView {
    var onClaimedFocus: (() -> Void)?
    var onKeyDown: ((String?, UInt16, NSEvent.ModifierFlags) -> Bool)?
    private var pendingFocusRequest = false

    override var acceptsFirstResponder: Bool {
        true
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if pendingFocusRequest {
            requestFocusIfNeeded()
        }
    }

    /// Takes the keyboard now, or as soon as the view is in a window.
    func requestFocusIfNeeded() {
        guard let window else {
            pendingFocusRequest = true
            return
        }
        pendingFocusRequest = false
        window.makeFirstResponder(self)
        onClaimedFocus?()
    }

    override func keyDown(with event: NSEvent) {
        if let responder = window?.firstResponder {
            if responder is NSText { return }
            if responder !== self, responder !== window { return }
        }
        if onKeyDown?(event.charactersIgnoringModifiers, event.keyCode, event.modifierFlags) == true {
            return
        }
        super.keyDown(with: event)
    }
}
