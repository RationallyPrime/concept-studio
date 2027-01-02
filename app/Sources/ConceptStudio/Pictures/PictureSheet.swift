import ConceptCore
import ShotsMedia
import SwiftUI

struct PictureSheet: View {
    let session: StudioSession
    let client: ImageModelClient
    let purpose: PicturePurpose
    let destination: String
    let aspect: Double?
    let caution: @MainActor (GeneratedPicture) -> String?
    let keep: (GeneratedPicture) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var recipe = PictureRecipe(model: .sunburst)
    @State private var models = [PictureModel]()
    @State private var sources: [PictureSource]
    @State private var markup: Data?
    @State private var preview: Data?
    @State private var attempts = [Candidate]()
    @State private var selection: UUID?
    @State private var task: Task<Void, Never>?
    @State private var message = ""
    @State private var error = ""
    @State private var confirmClose = false
    @State private var priorPrompt: String?
    @State private var marking = false
    @State private var comparing = true

    struct Candidate: Identifiable {
        var id: UUID {
            result.id
        }

        let result: GeneratedPicture
        /// The first picture sent for this attempt. The list on the left can change afterwards.
        let base: Data?
        var kept = false

        /// Records what the attempt was made from: the pictures sent, and the rehearsal any of them came from.
        init(_ picture: GeneratedPicture, from sources: [PictureSource], sent: [PictureInput]) {
            var picture = picture
            picture.receipt.staging = sources.lazy.compactMap(\.staging).first
            result = picture
            base = sent.first?.png
        }

        /// The result as the next picture to edit, still linked to the rehearsal.
        var asBase: PictureSource {
            var source = PictureSource(png: result.png, name: result.filename)
            source.staging = result.receipt.staging
            return source
        }
    }

    init(
        session: StudioSession,
        purpose: PicturePurpose,
        destination: String,
        inputs: [PictureSource],
        aspect: Double? = nil,
        attempts: [Candidate] = [],
        caution: @escaping @MainActor (GeneratedPicture) -> String? = { _ in nil },
        transport: any HTTPTransport = URLSessionTransport(),
        keep: @escaping (GeneratedPicture) throws -> Void
    ) {
        client = ImageModelClient(keys: session.keyStore, transport: transport)
        self.session = session
        self.purpose = purpose
        self.destination = destination
        self.aspect = aspect
        self.caution = caution
        self.keep = keep
        _sources = State(initialValue: inputs)
        _attempts = State(initialValue: attempts)
        _selection = State(initialValue: attempts.last?.id)
    }

    private var chosen: Candidate? {
        attempts.first { $0.id == selection }
    }

    private var empty: Bool {
        recipe.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var lab: String {
        recipe.model.traits.lab
    }

    private var running: Bool {
        task != nil
    }

    private var hasDrafts: Bool {
        attempts.contains { !$0.kept }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Make or edit with AI").font(.title2.bold())
                Text(destination).foregroundStyle(.secondary)
                Spacer()
                Button("Done") { if hasDrafts { confirmClose = true } else { dismiss() }}
                    .keyboardShortcut(.cancelAction).disabled(running)
            }
            Divider()
            if models.isEmpty {
                ContentUnavailableView {
                    Label("Connect an image provider", systemImage: "key")
                } description: {
                    Text("You only need one API key for pictures, from "
                        + "\(PictureModel.labs.map(\.lab).formatted(.list(type: .or))).")
                } actions: {
                    FilmSetupButton(session: session, operation: .picture, onReturn: loadModels)
                }
            } else {
                HStack(alignment: .top, spacing: 16) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            settings
                            references
                            promptEditor
                        }.padding(3)
                    }.frame(width: 352).disabled(running)
                    Divider()
                    gallery
                }
            }
            if !error.isEmpty { FailureNotice(error) }
            if running {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(message)
                    Spacer()
                    Button("Cancel") { task?.cancel() }
                }
            }
        }
        .padding(20).frame(width: 935, height: 702)
        .instantPrintGround()
        .interactiveDismissDisabled(hasDrafts || running)
        .confirmationDialog("Discard unkept pictures?", isPresented: $confirmClose) {
            Button("Discard and close", role: .destructive) { dismiss() }
        }
        .onAppear(perform: loadModels)
        .onDisappear { task?.cancel() }
        .sheet(isPresented: $marking) {
            if let first = sources.first {
                PictureMarkup(source: first, markup: $markup)
            }
        }
    }

    private func loadModels() {
        guard models.isEmpty else { return }
        guard !session.demoMode else { error = "Open a local project to make pictures."; return }
        do {
            models = try client.availableModels()
            guard let first = models.first else { return }
            let saved = session.preferences.string(forKey: purpose.preference)
            recipe.model = models.first { $0.rawValue == saved } ?? first
            switch purpose {
            case .asset(.character), .asset(.outfit): recipe.shape = .portrait
            case .plate, .first, .last: recipe.shape = aspect.map(PictureRecipe.Shape.nearest) ?? .wide
            default: break
            }
        } catch { self.error = StudioSession.describe(error) }
    }

    private var settings: some View {
        let traits = recipe.model.traits
        return VStack(alignment: .leading, spacing: 8) {
            Picker("Model", selection: $recipe.model) {
                ForEach(models, id: \.self) { model in Text(model.title).tag(model) }
            }.onChange(of: recipe.model) { _, model in
                if !model.traits.marksAreas { markup = nil }
                recipe.fitModel()
            }
            Text(traits.limits).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Picker("Frame", selection: $recipe.shape) {
                ForEach(PictureRecipe.Shape.allCases, id: \.self) { shape in
                    let (w, h) = shape.pixels
                    Text(traits.exactPixels ? "\(shape.rawValue) · \(w) × \(h)" : shape.rawValue).tag(shape)
                }
            }
            if !traits.resolutions.isEmpty {
                Picker("Size", selection: $recipe.resolution) {
                    ForEach(traits.resolutions, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)
            }
            if !traits.qualities.isEmpty {
                Picker("Quality", selection: $recipe.quality) {
                    ForEach(traits.qualities, id: \.self) { Text($0.rawValue).tag($0) }
                }
            }
            if traits.transparent {
                Toggle("Transparent background", isOn: $recipe.transparent)
            }
            if case .training = purpose {
                Label(
                    "An edit can change a face and weaken likeness training. Compare before keeping.",
                    systemImage: "exclamationmark.triangle"
                ).foregroundStyle(InstantPrint.attentionText)
            }
        }
    }

    private var references: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Pictures").font(.headline)
                Spacer()
                if let project = session.production {
                    Menu("Cast & World") {
                        ForEach(project.assets.filter { !$0.pictures.isEmpty }) { asset in
                            Menu(asset.title) {
                                ForEach(asset.pictures) { picture in
                                    Button(picture.name) {
                                        do { try sources.append(PictureSource(
                                            file: picture.source(in: project.directory),
                                            name: picture.name
                                        )) } catch { self.error = StudioSession.describe(error) }
                                    }
                                }
                            }
                        }
                    }.fixedSize()
                }
                Button("Files…") { sources += ProjectAccess.chooseImages().map { PictureSource(file: $0) } }
            }
            if sources.isEmpty {
                Text("No pictures selected. Start with words alone.").foregroundStyle(.secondary)
            } else {
                ForEach(Array(sources.enumerated()), id: \.element.id) { index, item in
                    HStack {
                        thumbnail(item).frame(width: 48, height: 52)
                        VStack(alignment: .leading) {
                            Text(index == 0 ? "1 · Base" : "\(index + 1) · Reference").font(.caption.bold())
                            Text(item.name).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer()
                        if index > 0 {
                            Button("Move up", systemImage: "arrow.up") {
                                if index == 1 { markup = nil }
                                sources.swapAt(index, index - 1)
                            }.labelStyle(.iconOnly)
                        }
                        Button("Remove", systemImage: "xmark") {
                            if index == 0 { markup = nil }
                            sources.remove(at: index)
                        }.labelStyle(.iconOnly)
                    }
                }
                if recipe.model.traits.marksAreas {
                    HStack {
                        Button(markup == nil ? "Mark an area…" : "Redraw markup…") { marking = true }
                        if markup != nil { Button("Clear markup") { markup = nil }}
                    }
                }
            }
        }
    }

    @ViewBuilder private func thumbnail(_ item: PictureSource) -> some View {
        if let file = item.file {
            PhotoView(url: file, fill: false)
        } else if let data = item.data, let image = NSImage(data: data) {
            Image(nsImage: image).resizable()
                .scaledToFit()
        }
    }

    private var promptEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Direction").font(.headline)
                Spacer()
                if !purpose.suggestions.isEmpty, !sources.isEmpty {
                    Menu("Prep a reference") {
                        ForEach(purpose.suggestions, id: \.0) { title, prompt in
                            Button(title) { priorPrompt = recipe.prompt; recipe.prompt = prompt }
                        }
                    }.fixedSize()
                }
            }
            TextEditor(text: $recipe.prompt).accessibilityLabel("Picture direction").font(.body).frame(height: 108)
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(.quaternary))
            ImprovePromptControls(session: session, direction: $recipe.prompt, previous: $priorPrompt) {
                let files = sources, marks = markup
                let pictures = try await Task.detached(priority: .userInitiated) {
                    try PicturePrompt.references(files, markup: marks)
                }.value
                return try PicturePrompt.Request(
                    pictures: pictures, guide: PicturePrompt.guide(for: recipe, marked: marks != nil)
                )
            }
            FilmSetupButton(session: session, operation: .prompt, label: "Set up prompt writing…")
                .disabled(running)
            Text("Send the prompt and \(sources.count) picture(s) to \(lab) from this Mac. No rental.")
                .font(.callout)
            Text("≈ $\(recipe.usd(sending: sources.count), specifier: "%.3f") USD \(recipe.model.traits.priceNote)")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if sources.count > recipe.model.traits.maxPictures {
                Text("Remove \(sources.count - recipe.model.traits.maxPictures) picture(s) to use this model.")
                    .font(.callout).foregroundStyle(InstantPrint.attentionText)
            }
            Button(attempts.isEmpty ? "Generate with \(lab)" : "Generate again with \(lab)") { generate() }
                .buttonStyle(.borderedProminent)
                .disabled(empty || session.demoMode || sources.count > recipe.model.traits.maxPictures)
        }
    }

    private var gallery: some View {
        VStack(spacing: 10) {
            if comparing, preview == nil, let chosen, let base = chosen.base.flatMap(NSImage.init(data:)),
               let image = NSImage(data: chosen.result.png) {
                HStack(alignment: .top, spacing: 12) {
                    compared("Base") { Image(nsImage: base).resizable().scaledToFit() }
                    compared("Result") { Image(nsImage: image).resizable().scaledToFit() }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let bytes = preview ?? chosen?.result.png ?? sources.first?.data,
                      let image = NSImage(data: bytes) {
                Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let file = sources.first?.file {
                PhotoView(url: file, fill: false).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView(
                    "Start a new picture",
                    systemImage: "photo",
                    description: Text("Describe the image, or select a picture to edit. Originals stay in place.")
                )
            }
            if !attempts.isEmpty {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(Array(attempts.enumerated()), id: \.element.id) { index, item in
                            if let image = NSImage(data: item.result.png) {
                                Button(action: { selection = item.id }, label: {
                                    Image(nsImage: image).resizable().scaledToFit().frame(width: 65, height: 70)
                                        .overlay { if selection == item.id { RoundedRectangle(cornerRadius: 4)
                                                .stroke(Color.accentColor, lineWidth: 2)
                                        }}
                                        .overlay(alignment: .topTrailing) {
                                            if item.kept { Image(systemName: "checkmark.circle.fill") }
                                        }
                                }).buttonStyle(.plain).accessibilityLabel("Picture \(index + 1)")
                            }
                        }
                    }.padding(2)
                }.frame(height: 80)
            }
            if let chosen, preview == nil, let caution = caution(chosen.result) {
                Label(caution, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(InstantPrint.attentionText)
            }
            if let chosen, preview == nil {
                let receipt = chosen.result.receipt
                HStack {
                    Text("\(receipt.recipe.model.title) · \(receipt.width) × \(receipt.height)")
                    if let dollars = receipt.estimatedUSD { Text("≈ $\(dollars, specifier: "%.3f") USD") }
                }.font(.caption).foregroundStyle(.secondary)
                HStack {
                    if chosen.base != nil {
                        Toggle("Compare with base", isOn: $comparing)
                    }
                    Button("Use as base") {
                        sources = [chosen.asBase]
                        markup = nil; priorPrompt = nil; recipe.prompt = ""; selection = nil
                    }
                    if !chosen.kept {
                        Button("Discard", role: .destructive) {
                            attempts.removeAll { $0.id == chosen.id }
                            selection = attempts.last?.id
                        }
                        Button("Keep in \(destination)") { save(chosen) }.buttonStyle(.borderedProminent)
                    } else { Label("Kept", systemImage: "checkmark") }
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity).disabled(running)
    }

    private func compared(_ title: String, @ViewBuilder picture: () -> some View) -> some View {
        VStack(spacing: 6) {
            picture().frame(maxWidth: .infinity, maxHeight: .infinity)
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func save(_ candidate: Candidate) {
        do {
            try keep(candidate.result)
            if let index = attempts.firstIndex(where: { $0.id == candidate.id }) { attempts[index].kept = true }
            error = ""
            if case .asset = purpose { return }
            dismiss()
        } catch { self.error = StudioSession.describe(error) }
    }

    private func run(_ title: String, action: @escaping @MainActor () async throws -> Void) {
        guard !running, !session.demoMode else { return }
        message = title
        error = ""
        task = Task {
            defer { preview = nil; task = nil }
            do { try await action() } catch {
                self.error = Task.isCancelled ? "Cancelled. A submitted request may still be billed." :
                    StudioSession.describe(error)
            }
        }
    }

    private func generate() {
        run("Making a picture with \(recipe.model.title)…") {
            try await session.requireFilmMayGo(to: recipe.model.provider)
            let files = sources
            let inputs = try await Task.detached(priority: .userInitiated) { try files.map { try $0.input() }}.value
            session.preferences.set(recipe.model.rawValue, forKey: purpose.preference)
            let result = try await client.generate(recipe, inputs: inputs, markup: markup) { data in
                await MainActor.run { preview = data }
            }
            try Task.checkCancellation()
            let item = Candidate(result, from: files, sent: inputs)
            attempts.append(item)
            selection = item.id
        }
    }
}
