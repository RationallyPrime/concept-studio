import AppKit
import PrevisCore
import SwiftUI

/// The film's script, with what the cut has for the selected words beside it.
struct ScreenplayView: View {
    let session: StudioSession
    @State private var coverage = ScreenplayCoverage()
    @State private var matches: [Int] = []
    @FocusState private var searching: Bool

    private var desk: ScreenplayDesk {
        session.screenplay
    }

    var body: some View {
        Group {
            if let project = session.production {
                if let screenplay = desk.screenplay {
                    HStack(spacing: 0) {
                        VStack(spacing: 0) {
                            toolbar(screenplay)
                            Divider()
                            ScreenplayReader(desk: desk, screenplay: screenplay, coverage: coverage, matches: matches)
                        }
                        Divider()
                        ScreenplayInspector(
                            session: session, project: project, screenplay: screenplay, coverage: coverage
                        ).frame(width: 320)
                    }
                } else { unavailable(project) }
            }
        }
        .task(id: Reading(
            links: desk.screenplay?.record, scenes: session.production?.scenes, edits: session.outsideEdits
        )) { await readCut() }
        .onChange(of: desk.screenplay?.script.revision, initial: true) { find() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            desk.reload(session.production)
        }
    }

    private struct Reading: Equatable {
        let links: ScreenplayLinks?
        let scenes: [PrevisScene]?
        let edits: Int
    }

    private func readCut() async {
        guard let project = session.production, let links = desk.screenplay?.record.links else { return }
        let scenes = Set(links.flatMap(\.targets).map(\.sceneID))
        guard let updated = try? await ScreenplayCoverage(project, scenes: scenes), !Task.isCancelled else { return }
        coverage = updated
    }

    // MARK: - Finding a place

    private func find() {
        matches = desk.screenplay?.script.search(desk.words) ?? []
    }

    private func toolbar(_ screenplay: ProductionScreenplay) -> some View {
        HStack(spacing: 14) {
            // The name goes first when a search needs the room.
            ViewThatFits(in: .horizontal) {
                Text(screenplay.name).font(.system(size: 15, weight: .bold)).lineLimit(1).truncationMode(.middle)
                    .accessibilityAddTraits(.isHeader).help(screenplay.name)
                    .frame(minWidth: 80, idealWidth: 80, maxWidth: .infinity, alignment: .leading)
                Color.clear.frame(width: 0, height: 1)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Menu("Go to scene") {
                ForEach(screenplay.script.passages.indices.filter {
                    screenplay.script.passages[$0].kind == .heading
                }, id: \.self) { index in
                    Button(screenplay.script.passages[index].text) { desk.select(index ... index) }
                }
            }.fixedSize()
            HStack(spacing: 6) {
                TextField("Find in the script", text: Bindable(desk).words).textFieldStyle(.roundedBorder)
                    .frame(width: desk.words.isEmpty ? 170 : 130).focused($searching).onSubmit { step(1) }
                    .onChange(of: desk.words) {
                        find()
                        if let first = matches.first { desk.select(first ... first) }
                    }
                if !desk.words.isEmpty {
                    Text(place).font(.callout).monospacedDigit().fixedSize().foregroundStyle(StudioStyle.supportingText)
                    Button("Previous match", systemImage: "chevron.up") { step(-1) }
                        .labelStyle(.iconOnly).disabled(matches.isEmpty)
                    Button("Next match", systemImage: "chevron.down") { step(1) }
                        .labelStyle(.iconOnly).disabled(matches.isEmpty)
                }
            }
        }
        .background {
            Button("Find") { searching = true }.keyboardShortcut("f", modifiers: .command)
                .opacity(0).accessibilityHidden(true)
        }
        .padding(.horizontal, 24).padding(.vertical, 10)
    }

    private var place: String {
        guard !matches.isEmpty else { return "Not found" }
        let current = desk.selection.flatMap { matches.firstIndex(of: $0.lowerBound) }
        return current.map { "\($0 + 1) of \(matches.count)" } ?? "\(matches.count) found"
    }

    private func step(_ direction: Int) {
        guard !matches.isEmpty else { return }
        let here = desk.selection?.lowerBound ?? -1
        let next = direction > 0 ? matches.first { $0 > here } ?? matches.first
            : matches.last { $0 < here } ?? matches.last
        if let next { desk.select(next ... next) }
    }

    // MARK: - Without a script to show

    private func unavailable(_ project: ProductionProject) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(desk.problem == nil ? "No screenplay" : "This screenplay can’t be shown")
                .font(.system(size: 20, weight: .bold)).accessibilityAddTraits(.isHeader)
            Text(desk.problem ?? "Add a Fountain file to read the script beside the film.")
                .fixedSize(horizontal: false, vertical: true)
            ForEach(desk.files, id: \.self) { file in
                Button("Use “\(URL(fileURLWithPath: file).lastPathComponent)”") { session.useScreenplay(file) }
                    .disabled(!project.isWritable)
            }
            Button("Add screenplay…") { session.chooseScreenplay() }.disabled(!project.isWritable)
        }.frame(maxWidth: 520, alignment: .leading).padding(32)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// The pages. A click selects a passage, a click on a name selects what they say, and Shift-click extends it.
struct ScreenplayReader: View {
    let desk: ScreenplayDesk
    let screenplay: ProductionScreenplay
    let coverage: ScreenplayCoverage
    let matches: [Int]
    @FocusState private var focused: Bool

    var body: some View {
        let found = Set(matches)
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    title
                    ForEach(screenplay.script.passages.indices, id: \.self) { index in
                        Button { select(index) } label: {
                            ScreenplayRow(
                                passage: screenplay.script.passages[index],
                                state: coverage.state(for: screenplay.targets(at: index)),
                                selected: desk.selection?.contains(index) == true, found: found.contains(index)
                            )
                        }.buttonStyle(.plain).id(index)
                            .accessibilityAddTraits(desk.selection?.contains(index) == true ? .isSelected : [])
                    }
                }
                .padding(.vertical, 36).padding(.trailing, 44).padding(.leading, 14)
                .frame(maxWidth: 700).background(InstantPrint.paper)
                .shadow(color: .black.opacity(0.10), radius: 3, y: 1.5)
                .padding(20).frame(maxWidth: .infinity)
            }
            .focusable().focusEffectDisabled().focused($focused)
            .onKeyPress(.downArrow) { move(1) }
            .onKeyPress(.upArrow) { move(-1) }
            .onChange(of: desk.reveals, initial: true) {
                guard let selection = desk.selection else { return }
                scroll.scrollTo(selection.lowerBound, anchor: .center)
            }
        }
    }

    @ViewBuilder private var title: some View {
        if !screenplay.script.title.isEmpty {
            VStack(spacing: 6) {
                ForEach(Array(screenplay.script.title.enumerated()), id: \.offset) { _, entry in
                    let main = entry.key.lowercased() == "title"
                    Text((main ? "" : entry.key + ": ") + entry.lines.joined(separator: main ? "\n" : " "))
                        .font(.system(size: main ? 17 : 12.5, weight: main ? .bold : .regular, design: .monospaced))
                }
            }.multilineTextAlignment(.center).frame(maxWidth: .infinity).padding(.bottom, 30)
        }
    }

    private func select(_ index: Int) {
        // A click on a passage doesn't bring the arrow keys here by itself.
        focused = true
        let range = screenplay.script.speech(at: index)
        if NSEvent.modifierFlags.contains(.shift), let old = desk.selection {
            desk.select(
                min(old.lowerBound, range.lowerBound) ... max(old.upperBound, range.upperBound), revealing: false
            )
        } else { desk.select(range, revealing: false) }
    }

    private func move(_ step: Int) -> KeyPress.Result {
        guard let old = desk.selection else { return .ignored }
        let next = step > 0 ? old.upperBound + 1 : old.lowerBound - 1
        guard screenplay.script.passages.indices.contains(next) else { return .ignored }
        // Onto a speech from either side, all of it, as a click on the name does.
        let start = screenplay.script.cue(of: next)
        desk.select(screenplay.script.speech(at: start))
        return .handled
    }
}

private struct ScreenplayRow: View {
    let passage: Screenplay.Passage
    let state: ScreenplayCoverage.State?
    let selected: Bool
    let found: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            // Always there, so a line keeps its place when it gets a mark.
            Image(systemName: state?.symbol ?? "circle").font(.system(size: 9))
                .foregroundStyle(state == .inCut ? InstantPrint.developerButton : InstantPrint.inkSecondary)
                .opacity(state == nil ? 0 : 1).help(state?.label ?? "").frame(width: 14)
            text.frame(maxWidth: .infinity, alignment: alignment)
        }
        .padding(.top, passage.kind.joinsAbove ? 1 : 13).padding(.bottom, 1)
        .background(alignment: .bottom) {
            if selected || found {
                RoundedRectangle(cornerRadius: 4)
                    .fill(InstantPrint.triggerMark.opacity(selected ? 0.75 : 0.3))
                    .padding(.top, passage.kind.joinsAbove ? 0 : 11)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([passage.kind.label, passage.text, state?.label].compactMap(\.self).joined(separator: ", "))
    }

    private var text: some View {
        Text(ScreenplayText.styled(passage.text))
            .font(.system(size: 13, weight: passage.kind.isStrong ? .bold : .regular, design: .monospaced))
            .italic(passage.kind == .lyric || passage.kind == .synopsis || passage.kind == .note)
            .foregroundStyle(passage.kind.isAside ? InstantPrint.inkSecondary : InstantPrint.ink)
            .lineSpacing(3).multilineTextAlignment(alignment == .center ? .center : .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, passage.kind.indent).padding(.trailing, passage.kind == .dialogue ? 60 : 0)
    }

    private var alignment: Alignment {
        switch passage.kind {
        case .transition: .trailing
        case .centered: .center
        default: .leading
        }
    }
}

extension Screenplay.Kind {
    var label: String {
        switch self {
        case .heading: "Scene heading"
        case .action: "Action"
        case .sound: "Sound"
        case .character: "Character"
        case .dialogue: "Dialogue"
        case .parenthetical: "How it’s said"
        case .transition: "Transition"
        case .lyric: "Lyric"
        case .centered: "Centred text"
        case .section: "Section"
        case .synopsis: "Synopsis"
        case .note: "Writer’s note"
        }
    }

    fileprivate var isStrong: Bool {
        [.heading, .sound, .section].contains(self)
    }

    fileprivate var isAside: Bool {
        [.section, .synopsis, .note].contains(self)
    }

    fileprivate var joinsAbove: Bool {
        isSpeech && self != .character
    }

    fileprivate var indent: CGFloat {
        switch self {
        case .character: 180
        case .parenthetical: 130
        case .dialogue, .lyric: 80
        default: 0
        }
    }
}

extension ScreenplayCoverage.State {
    var label: String {
        switch self {
        case .inCut: "In the cut"
        case .noMovie: "In the cut without a take"
        case .notInCut: "Linked, not in the cut"
        case .sceneOnly: "Linked to a scene, no shot yet"
        case .missing: "The linked shot is missing"
        }
    }

    var symbol: String {
        switch self {
        case .inCut: "circle.fill"
        case .noMovie, .notInCut: "circle.lefthalf.filled"
        case .sceneOnly: "circle"
        case .missing: "exclamationmark.triangle"
        }
    }
}

enum ScreenplayText {
    /// Shows *italic*, **bold** and _underlined_ words the way Fountain means them.
    static func styled(_ text: String) -> AttributedString {
        var result = AttributedString(text)
        let marks: [(String, InlinePresentationIntent?)] = [
            ("***", [.stronglyEmphasized, .emphasized]), ("**", .stronglyEmphasized), ("*", .emphasized), ("_", nil),
        ]
        for (mark, intent) in marks {
            var start = result.startIndex
            while let open = result[start...].range(of: mark), let close = result[open.upperBound...].range(of: mark) {
                let words = open.upperBound ..< close.lowerBound
                guard let first = result[words].characters.first, let last = result[words].characters.last,
                      !first.isWhitespace, !last.isWhitespace, !result[words].characters.contains(where: \.isNewline)
                else {
                    start = open.upperBound
                    continue
                }
                if let intent {
                    result[words].inlinePresentationIntent = (result[words].inlinePresentationIntent ?? [])
                        .union(intent)
                } else { result[words].underlineStyle = .single }
                let kept = result.characters.distance(from: result.startIndex, to: open.lowerBound)
                    + result.characters.distance(from: open.upperBound, to: close.lowerBound)
                result.removeSubrange(close)
                result.removeSubrange(open)
                start = result.characters.index(result.startIndex, offsetBy: kept)
            }
        }
        return result
    }
}
