import SwiftUI

/// Two versions of the same words, when someone else's were saved first.
struct WordsConflict: Identifiable {
    let id = UUID()
    /// Where the words belong.
    let title: String
    let saved: String
    let mine: String
    let keepSaved: @MainActor () -> Void
    let keepMine: @MainActor () -> Void
}

/// Shows both versions and lets the person choose. The one not chosen can be copied first.
struct WordsConflictSheet: View {
    let session: StudioSession
    let conflict: WordsConflict

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("This text changed while you were editing it").font(.title2.bold())
            Text("\(conflict.title) was saved outside this window first. Choose which words to keep.")
            HStack(alignment: .top, spacing: 14) {
                words("Saved now", conflict.saved)
                words("Yours, not saved", conflict.mine)
            }
            HStack {
                Spacer()
                Button("Keep the saved text") { session.conflict = nil; conflict.keepSaved() }
                Button("Use my text") { session.conflict = nil; conflict.keepMine() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(22).frame(width: 720)
        // Closing it any other way would drop someone's words without asking.
        .interactiveDismissDisabled()
    }

    private func words(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            ScrollView {
                Text(text.isEmpty ? "Empty" : text).textSelection(.enabled)
                    .foregroundStyle(text.isEmpty ? .secondary : .primary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8)
            }
            .frame(height: 220).background(.background, in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.separator))
        }
    }
}

/// Says what Undo or Redo just did and where, with a way to go there.
struct FilmUndoNotice: View {
    let session: StudioSession
    let undo: FilmUndo

    var body: some View {
        if let notice = undo.notice {
            HStack(spacing: 12) {
                Text(notice.text).lineLimit(2).textSelection(.enabled)
                Button("Show") { session.open(notice.place); undo.notice = nil }
                Button("Close", systemImage: "xmark") { undo.notice = nil }.labelStyle(.iconOnly)
            }
            .font(.system(size: 13.5)).buttonStyle(.plain).foregroundStyle(InstantPrint.frameText)
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(InstantPrint.frame, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(InstantPrint.frameRule))
            .padding(.bottom, 76)
            .task(id: notice.id) {
                AccessibilityNotification.Announcement(notice.text).post()
                try? await Task.sleep(for: .seconds(8))
                if !Task.isCancelled { undo.notice = nil }
            }
        }
    }
}
