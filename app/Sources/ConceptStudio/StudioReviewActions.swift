import AppKit
import ConceptCore
import Foundation

enum ReviewFilter: CaseIterable, Equatable, Sendable {
    case all, notFinal, attention, edited, final, excluded

    var title: String {
        switch self {
        case .all: "All"
        case .notFinal: "Not final"
        case .attention: "Needs attention"
        case .edited: "Edited"
        case .final: "Final"
        case .excluded: "Excluded"
        }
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

    static func apply(
        click id: String,
        modifier: Modifier,
        order: [String],
        current: Set<String>,
        anchor: String?,
        leadID: String? = nil
    ) -> Self {
        let visible = Set(order)
        var next = current.intersection(visible)
        if next.isEmpty, let leadID, visible.contains(leadID) {
            next = [leadID]
        }
        let resolvedAnchor = anchor.flatMap { visible.contains($0) ? $0 : nil }
            ?? leadID.flatMap { visible.contains($0) ? $0 : nil }

        switch modifier {
        case .shift:
            if let resolvedAnchor,
               let start = order.firstIndex(of: resolvedAnchor),
               let end = order.firstIndex(of: id) {
                return Self(
                    selectedIDs: Set(order[min(start, end) ... max(start, end)]),
                    anchorID: resolvedAnchor
                )
            }
            return Self(selectedIDs: [id], anchorID: id)
        case .command:
            if next.contains(id) {
                next.remove(id)
            } else {
                next.insert(id)
            }
            return Self(selectedIDs: next, anchorID: id)
        case .none:
            return Self(selectedIDs: [id], anchorID: id)
        }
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
        guard let backup = recaptionBackups[id],
              !runPendingIDs.contains(id),
              let image = project?.images.first(where: { $0.id == id }) else { return false }
        return CaptionDraft(text: image.caption, isFinal: image.isFinal) != backup
    }

    func recaptionSample(_ id: String) {
        if !busy,
           let currentProject = project,
           !currentProject.job.concepts.isEmpty,
           projectState.notSure[id] == nil,
           let image = currentProject.images.first(where: { $0.id == id }),
           !image.isFinal,
           !hasUnsavedCaption(for: image) {
            recaptionBackups[id] = image.caption.isBlank
                ? nil
                : CaptionDraft(text: image.caption, isFinal: image.isFinal)
        }
        caption(only: [id], overwrite: true)
    }

    func undoRecaption(for id: String) {
        guard !busy, !editing, !runPendingIDs.contains(id), let backup = recaptionBackups[id] else { return }
        captionDrafts[id] = nil
        recaptionBackups[id] = nil
        saveCaption(id: id, text: backup.text, final: backup.isFinal)
    }

    func clearRecaptionBackups(for ids: Set<String>) {
        for id in ids {
            recaptionBackups[id] = nil
        }
    }
}
