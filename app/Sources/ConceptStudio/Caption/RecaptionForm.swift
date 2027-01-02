import SwiftUI

/// Re-caption one picture or many, with what to change. Captions the person edited by hand are only replaced when
/// they say so here.
struct RecaptionForm: View {
    @Bindable var session: StudioSession
    let ids: Set<String>
    var started: () -> Void = {}
    @State private var note = ""
    @State private var replacingEdited = false

    private var edited: Set<String> {
        session.handEdited(among: ids)
    }

    /// With one picture the words and the button say it. With several, it is a switch that starts off.
    private var replaces: Bool {
        ids.count == 1 ? !edited.isEmpty : replacingEdited
    }

    private var count: Int {
        replaces ? ids.count : ids.count - edited.count
    }

    private var title: String {
        if ids.count > 1 { return "Re-caption \(count) prints" }
        return edited.isEmpty ? "Re-caption" : "Replace my caption"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField(
                "What to change (optional)", text: $note, prompt: Text("For example: stop mentioning the earring"),
                axis: .vertical
            )
            .lineLimit(1 ... 4).textFieldStyle(.roundedBorder)
            if ids.count == 1, !edited.isEmpty {
                explanation("You edited this caption by hand. Re-captioning replaces your words, and Undo re-caption "
                    + "brings them back.")
            } else if !edited.isEmpty {
                Toggle("Also replace the \(edited.count) you edited by hand", isOn: $replacingEdited)
                    .toggleStyle(.checkbox)
            }
            Button(title) {
                session.recaption(ids, note: note, replacingEdited: replaces)
                started()
            }
            .buttonStyle(PrintButtonStyle(kind: .primary))
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(session.busy || session.editing || count == 0)
            .help("Write the new captions (⌘↩)")
            explanation(session.demoMode ? "Prepared offline captions; no provider request."
                : "Uses your Captioning choices and your provider account credits.")
        }
    }

    private func explanation(_ text: String) -> some View {
        Text(text).font(.system(size: 12.5)).foregroundStyle(InstantPrint.inkSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The form for one print, opened from its menu.
struct RecaptionSheet: View {
    let session: StudioSession
    let ids: Set<String>
    let done: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Re-caption \(ids.sorted().joined(separator: ", "))").font(.title3.weight(.semibold))
                .lineLimit(1).truncationMode(.middle)
            RecaptionForm(session: session, ids: ids, started: done)
            HStack {
                Spacer()
                Button("Cancel", action: done).keyboardShortcut(.cancelAction)
            }
        }
        .padding(20).frame(width: 420)
        .instantPrintGround()
        .environment(\.colorScheme, .light)
    }
}
