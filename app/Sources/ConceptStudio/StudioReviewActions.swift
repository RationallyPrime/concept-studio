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

    static func nextNonFinal(
        after id: String,
        order: [String],
        finalIDs: Set<String>,
        excludedIDs: Set<String> = []
    ) -> String? {
        guard let index = order.firstIndex(of: id) else { return nil }
        return order.dropFirst(index + 1).first { !finalIDs.contains($0) && !excludedIDs.contains($0) }
    }
}

extension StudioSession {
    func canUndoRecaption(for id: String) -> Bool {
        recaptionBackups[id] != nil && !runPendingIDs.contains(id) && project?.images.contains { $0.id == id } == true
    }

    func canRecaption(_ image: ProjectImage) -> Bool {
        !image.isFinal && !hasUnsavedCaption(for: image)
    }

    func recaptionSample(_ id: String) {
        guard !editing, let image = project?.images.first(where: { $0.id == id }),
              canRecaption(image) else { return }
        caption(only: [id], overwrite: true, keepUndo: true)
    }

    func undoRecaption(for id: String) {
        guard !busy, !editing, canUndoRecaption(for: id), let backup = recaptionBackups[id] else { return }
        saveCaption(id: id, text: backup.text, final: backup.isFinal)
    }
}
