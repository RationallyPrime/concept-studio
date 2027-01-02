import SwiftUI

/// A command a screen offers the Edit menu.
struct MenuAction {
    let title: String
    let run: () -> Void
}

private struct SearchFilmKey: FocusedValueKey {
    typealias Value = MenuAction
}

private struct FindOnPageKey: FocusedValueKey {
    typealias Value = MenuAction
}

extension FocusedValues {
    /// Opens the search box for the film.
    var searchFilm: MenuAction? {
        get { self[SearchFilmKey.self] }
        set { self[SearchFilmKey.self] = newValue }
    }

    /// A page's own find, which Command-F reaches before the film's search.
    var findOnPage: MenuAction? {
        get { self[FindOnPageKey.self] }
        set { self[FindOnPageKey.self] = newValue }
    }
}

/// Edit menu: Command-F finds on the page when it can, and otherwise in the film.
struct SearchCommands: Commands {
    @FocusedValue(\.findOnPage) private var findOnPage
    @FocusedValue(\.searchFilm) private var searchFilm

    var body: some Commands {
        CommandGroup(after: .pasteboard) {
            Divider()
            Button(findOnPage?.title ?? "Find…") { (findOnPage ?? searchFilm)?.run() }
                .keyboardShortcut("f")
                .disabled(findOnPage == nil && searchFilm == nil)
            Button(searchFilm?.title ?? "Search film…") { searchFilm?.run() }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(searchFilm == nil)
        }
    }
}

/// The magnifying glass in the title strip, with the search box under it.
struct FilmSearchButton: View {
    let session: StudioSession
    /// Closes whatever covers the window, so the result can be seen.
    let leave: () -> Void
    @State private var presented = false
    @State private var words = ""
    @Environment(\.isEnabled) private var enabled

    private var title: String {
        session.production == nil ? "Search captions" : "Search film"
    }

    var body: some View {
        if session.production != nil || session.project != nil {
            Button(title, systemImage: "magnifyingglass") { presented = true }
                .labelStyle(.iconOnly).buttonStyle(.plain)
                .help(title + " (⇧⌘F)")
                .popover(isPresented: $presented, arrowEdge: .bottom) {
                    FilmSearchPanel(session: session, prompt: title, words: $words) { target in
                        presented = false
                        leave()
                        session.go(to: target)
                    }
                }
                .focusedSceneValue(\.searchFilm, enabled ? MenuAction(title: title + "…") { presented = true } : nil)
                .onChange(of: session.production?.id) { words = "" }
        }
    }
}

private struct FilmSearchPanel: View {
    let session: StudioSession
    let prompt: String
    @Binding var words: String
    let go: (SearchTarget) -> Void
    /// Nil while the film is being read.
    @State private var corpus: SearchCorpus?
    @State private var hits: [SearchHit] = []
    @State private var selected = 0
    @FocusState private var typing: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TextField(prompt, text: $words)
                .textFieldStyle(.roundedBorder).focused($typing).padding(12)
                .onSubmit { if hits.indices.contains(selected) { go(hits[selected].target) } }
                .onKeyPress(.downArrow) { move(1) }
                .onKeyPress(.upArrow) { move(-1) }
                .onKeyPress(.escape) { dismiss(); return .handled }
            if !words.isBlank {
                Divider()
                results
            }
        }
        .frame(width: 480)
        .onAppear { typing = true }
        .task {
            corpus = await session.searchCorpus()
            search()
        }
        .onChange(of: words) { search() }
    }

    @ViewBuilder private var results: some View {
        if let corpus {
            Text(summary(unread: corpus.unread)).font(.caption).foregroundStyle(StudioStyle.supportingText)
                .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 14).padding(.vertical, 6)
            if !hits.isEmpty { list }
        } else {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Reading…").font(.callout)
            }.padding(14)
        }
    }

    private var list: some View {
        let words = SearchWords(words)
        return ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(hits.indices, id: \.self) { index in
                        let document = hits[index].document
                        if index == 0 || hits[index - 1].document.group != document.group {
                            Text(document.group.title).font(.headline).accessibilityAddTraits(.isHeader)
                                .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 4)
                        }
                        row(hits[index], at: index, words: words).id(index)
                    }
                }.padding(.bottom, 8)
            }
            .frame(height: 380)
            .onChange(of: selected) { scroll.scrollTo(selected) }
        }
    }

    private func row(_ hit: SearchHit, at index: Int, words: SearchWords) -> some View {
        Button { go(hit.target) } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(hit.document.kind) · \(hit.document.place)")
                    .font(.caption).foregroundStyle(StudioStyle.supportingText).lineLimit(1).truncationMode(.middle)
                Text(marked(hit.excerpt, words)).font(.callout).lineLimit(2).multilineTextAlignment(.leading)
            }
            .padding(.horizontal, 14).padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(index == selected ? Color.secondary.opacity(0.18) : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(index == selected ? .isSelected : [])
    }

    private func marked(_ excerpt: String, _ words: SearchWords) -> AttributedString {
        var result = AttributedString(excerpt)
        for range in words.ranges(in: excerpt) {
            guard let found = Range(range, in: result) else { continue }
            result[found].inlinePresentationIntent = .stronglyEmphasized
        }
        return result
    }

    private func summary(unread: Int) -> String {
        let found = switch hits.count {
        case 0: "Nothing found."
        case 1: "1 result."
        default: "\(hits.count) results."
        }
        guard unread > 0 else { return found }
        return found + " Some files couldn’t be read, so their words were not searched."
    }

    private func search() {
        hits = corpus?.find(words) ?? []
        selected = 0
    }

    private func move(_ step: Int) -> KeyPress.Result {
        guard !hits.isEmpty else { return .ignored }
        selected = min(max(selected + step, 0), hits.count - 1)
        return .handled
    }
}
