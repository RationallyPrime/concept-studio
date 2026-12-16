import PrevisCore
import SwiftUI

struct StudioHelpView: View {
    enum Page: Int { case glossary, training, credits }

    @State private var query = ""
    @State private var selectedTerm: StudioTerm? = .train
    @State private var sectionID = ""
    @State private var page = Page.glossary

    init(page: Page = .glossary) {
        _page = State(initialValue: page)
    }

    private var matchingTerms: [StudioTerm] {
        StudioTerm.search(query, sectionID: sectionID)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 12) {
                Text("ConceptStudio help").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                HStack(spacing: 16) {
                    if let manual = Bundle.main.url(
                        forResource: "index",
                        withExtension: "html",
                        subdirectory: "Manual"
                    ) {
                        Button("User manual") { NSWorkspace.shared.open(manual) }.buttonStyle(.link)
                    }
                    BetaDocumentLinks()
                }
                Picker("Help topic", selection: $page) {
                    Text("Glossary").tag(Page.glossary)
                    Text("Training explained").tag(Page.training)
                    Text("Credits").tag(Page.credits)
                }.pickerStyle(.segmented).labelsHidden().accessibilityLabel("Help topic").frame(
                    maxWidth: .infinity,
                    alignment: .leading
                )
            }
            if page == .glossary {
                glossary
            } else if page == .training {
                ScrollView {
                    StudioExplanationContent().padding(.trailing, 12)
                        .frame(maxWidth: 760, alignment: .leading)
                }
            } else {
                credits
            }
        }
        .padding(24)
        .frame(minWidth: 640, minHeight: 480)
        .background(StudioStyle.canvas)
        .onChange(of: query) { _, query in selectMatch(preferFirst: !query.isEmpty) }
        .onChange(of: sectionID) { _, _ in selectMatch(preferFirst: false) }
    }

    private func selectMatch(preferFirst: Bool) {
        let terms = matchingTerms
        if preferFirst || !terms.contains(where: { $0 == selectedTerm }) { selectedTerm = terms.first }
    }

    private var credits: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Shots").font(.headline).accessibilityAddTraits(.isHeader)
                Text("Shots is derived from Blockout by Sam Wasserman (wassermanproductions.com), Apache-2.0.")
                Link(destination: URL(string: "https://wassermanproductions.com")!) {
                    Text("Sam Wasserman’s website").foregroundStyle(.primary)
                }
                .buttonStyle(.plain)
                Divider()
                Text(PrevisCoreAttribution.notice()).font(.callout).textSelection(.enabled)
                Divider()
                Text("Bundled dependencies").font(.headline).accessibilityAddTraits(.isHeader)
                Text("ConceptStudio bundles Yams (MIT), ONNX Runtime (MIT), "
                    + "Ubuntu Sans (Ubuntu Font Licence 1.0), and Sparkle in Developer ID builds (MIT/BSD/zlib).")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                BetaDocumentButton(title: "Third-party licences", document: .thirdPartyLicenses)
            }
            .frame(maxWidth: 760, alignment: .leading)
            .padding(.trailing, 12)
        }
        .accessibilityLabel("Shots credits and bundled dependency licences")
    }

    private var glossary: some View {
        let terms = matchingTerms
        return VStack(alignment: .leading, spacing: 14) {
            TextField("Search terms, aliases or definitions", text: $query)
                .textFieldStyle(.roundedBorder).accessibilityLabel("Search definitions")
            Picker("Section", selection: $sectionID) {
                Text("All sections").tag("")
                ForEach(StudioGlossaryCatalog.allSections) { Text($0.title).tag($0.id) }
            }.frame(maxWidth: .infinity, alignment: .leading)
            Divider()
            if terms.isEmpty {
                ContentUnavailableView.search(text: query).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(alignment: .top, spacing: 20) {
                    ScrollViewReader { scroll in
                        List(terms, selection: $selectedTerm) { term in
                            Text(term.title).tag(term)
                        }
                        .listStyle(.sidebar).accessibilityLabel("Matching definitions")
                        .onAppear { if let selectedTerm { scroll.scrollTo(selectedTerm.id, anchor: .center) } }
                        .onChange(of: selectedTerm) { _, term in
                            if let term { scroll.scrollTo(term.id, anchor: .center) }
                        }
                    }.frame(width: 200)
                    Divider()
                    if let term = terms.first(where: { $0 == selectedTerm }) ?? terms.first {
                        ScrollView {
                            StudioDefinitionContent(term: term) { related in
                                query = ""
                                sectionID = ""
                                selectedTerm = related
                            }.padding(.trailing, 8)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            Text(StudioGlossaryCatalog.supplied.scopeNote)
                .font(.caption).foregroundStyle(StudioStyle.supportingText)
                .fixedSize(horizontal: false, vertical: true)
                .help(StudioGlossaryCatalog.supplied.sourceNote + " " + StudioGlossaryCatalog.supplied.aliasNote)
        }
    }
}
