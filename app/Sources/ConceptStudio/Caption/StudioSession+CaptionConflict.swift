import ConceptCore

/// A caption someone else saved while the person was writing theirs.
extension StudioSession {
    func captionBasis(for id: String) -> String? {
        captionDrafts[id].flatMap { _ in captionBases[id] }
    }

    /// The saved caption is newer than the draft was written over. The draft stays until the person has chosen.
    func show(_ refused: CaptionConflict, draft: CaptionDraft) {
        let id = refused.id, saved = refused.current
        project?.applySavedCaption(id: id, text: saved.text, final: saved.isFinal)
        captionBases[id] = saved.version
        guard draft.text != saved.text else {
            captionDrafts[id] = nil
            if draft.isFinal != saved.isFinal { saveCaption(id: id, text: draft.text, final: draft.isFinal) }
            return
        }
        captionDrafts[id] = draft
        conflict = WordsConflict(
            title: id, saved: saved.text, mine: draft.text,
            keepSaved: { [weak self] in self?.captionDrafts[id] = nil },
            keepMine: { [weak self] in self?.saveCaption(id: id, text: draft.text, final: draft.isFinal) }
        )
    }
}
