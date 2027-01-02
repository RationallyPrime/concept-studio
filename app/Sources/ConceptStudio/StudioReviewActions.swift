import AppKit
import ConceptCore
import Foundation

enum ReviewFilter: String, CaseIterable, Sendable {
    case all = "All"
    case notFinal = "Not final"
    case attention = "Needs attention"
    case edited = "Edited"
    case final = "Final"
    case excluded = "Excluded"

    var title: String {
        rawValue
    }

    func matches(_ state: PrintState) -> Bool {
        switch self {
        case .all: true
        case .notFinal: state != .final && state != .excluded
        case .attention: state.needsAttention
        case .edited: state == .edited
        case .final: state == .final
        case .excluded: state == .excluded
        }
    }
}

struct ReviewSelection: Equatable, Sendable {
    var selectedIDs: Set<String>
    var anchorID: String?

    enum Modifier: Equatable, Sendable {
        case none
        case command
        case shift
    }

    static func modifier(from flags: NSEvent.ModifierFlags) -> Modifier {
        if flags.contains(.shift) { return .shift }
        if flags.contains(.command) { return .command }
        return .none
    }

    func clicking(_ id: String, modifier: Modifier, in order: [String], leadID: String? = nil) -> Self {
        switch modifier {
        case .shift:
            let start = anchorID.flatMap { order.firstIndex(of: $0) } ?? leadID.flatMap { order.firstIndex(of: $0) }
            if let start, let end = order.firstIndex(of: id) {
                return Self(selectedIDs: Set(order[min(start, end) ... max(start, end)]), anchorID: order[start])
            }
        case .command:
            var next = selectedIDs.intersection(order)
            if next.isEmpty, let leadID, order.contains(leadID) { next.insert(leadID) }
            if next.contains(id) {
                next.remove(id)
            } else {
                next.insert(id)
            }
            return Self(selectedIDs: next, anchorID: id)
        case .none: break
        }
        return Self(selectedIDs: [id], anchorID: id)
    }

    /// The first sample after `id` that is not in `skipped`. It never starts again from the top.
    static func next(after id: String, in order: [String], skipping skipped: Set<String>) -> String? {
        guard let index = order.firstIndex(of: id) else { return nil }
        return order.dropFirst(index + 1).first { !skipped.contains($0) }
    }
}

extension StudioSession {
    func canUndoRecaption(for id: String) -> Bool {
        recaptionBackups[id] != nil && !runPendingIDs.contains(id) && project?.images.contains { $0.id == id } == true
    }

    func canRecaption(_ image: ProjectImage) -> Bool {
        !image.isFinal && !hasUnsavedCaption(for: image)
    }

    /// Those of `ids` whose saved caption the person wrote or changed themselves.
    func handEdited(among ids: Set<String>) -> Set<String> {
        ids.intersection(project?.mediaState.editedCaptions ?? [])
    }

    /// Writes new captions for `ids`, with what the person asked for. Final captions and unsaved edits are never
    /// touched, and hand-edited ones only when the person chose to replace them. Each keeps its old words for Undo.
    func recaption(_ ids: Set<String>, note: String = "", replacingEdited: Bool = false) {
        let eligible = Set((project?.images ?? []).filter { ids.contains($0.id) && canRecaption($0) }.map(\.id))
        let chosen = replacingEdited ? eligible : eligible.subtracting(handEdited(among: eligible))
        guard !editing, !chosen.isEmpty else { return }
        caption(
            only: chosen, overwrite: true, keepUndo: true,
            note: note.trimmingCharacters(in: .whitespacesAndNewlines), replacingEdited: replacingEdited
        )
    }

    func undoRecaption(for id: String) {
        guard !busy, !editing, canUndoRecaption(for: id), let backup = recaptionBackups[id] else { return }
        saveCaption(id: id, text: backup.text, final: backup.isFinal)
    }
}
