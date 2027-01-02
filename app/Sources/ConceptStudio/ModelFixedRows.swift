import ConceptCore
import SwiftUI

/// Jobs whose model has a setting of its own. The menu shows that setting and changes it in place.
struct FixedModelRow: View {
    @Bindable var session: StudioSession
    let job: ModelJob
    let connected: Set<ModelAccount>
    @State var expanded = false

    var body: some View {
        switch job {
        case .makePicture: PictureModelRow(session: session, connected: connected, expanded: $expanded)
        case .judgeReport: judge
        case .cockpitWriter: CockpitWriterRow(session: session, expanded: $expanded)
        default: voices
        }
    }

    private var judge: some View {
        ModelRowFrame(
            title: job.title,
            summary: "\(session.gpu.captionModel) · Runs on the cloud GPU you rent",
            notes: [], expanded: $expanded
        ) {
            TextField("Model your cloud GPU runs", text: judgeModel).textFieldStyle(.roundedBorder)
            Text("The cloud GPU also captions with this model when you caption there.")
                .font(.callout).foregroundStyle(StudioStyle.supportingText)
            if session.gpu.captionModel != ProviderChoices.defaultSelfHostedModel {
                Button("Use our pick") { judgeModel.wrappedValue = ProviderChoices.defaultSelfHostedModel }
            }
        }
    }

    private var judgeModel: Binding<String> {
        Binding(
            get: { session.gpu.captionModel },
            set: { name in
                guard !session.demoMode else { return }
                // Captioning on that server has one model, so an unstarted project moves with it.
                if session.endpointKind == "vllm", session.project?.job.endpoints == nil {
                    session.modelName = name
                }
                session.gpu.captionModel = name
            }
        )
    }

    private var voices: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(job.title)
            Text("Chosen for each voice in Cast & World: \(Self.voiceLabs). Each uses that lab's API key and is "
                + "billed to it, not to a plan. Muse speaks only in Meta’s live voice service, so there are no "
                + "Muse voices.")
                .font(.callout).foregroundStyle(StudioStyle.supportingText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private static var voiceLabs: String {
        VoiceCastingProvider.allCases.compactMap { provider in
            provider.requestedModel.map { "\(provider.displayName) (\($0))" }
        }.formatted(.list(type: .or))
    }
}

/// Every picture screen remembers its own model. Choosing one here sets them all.
private struct PictureModelRow: View {
    @Bindable var session: StudioSession
    let connected: Set<ModelAccount>
    @Binding var expanded: Bool
    @State private var revision = 0

    var body: some View {
        ModelRowFrame(title: ModelJob.makePicture.title, summary: summary, notes: [], expanded: $expanded) {
            Picker("Model", selection: choice) {
                Text("Our pick").tag("")
                if saved.count > 1 { Text("Different on each screen").tag(Self.mixed) }
                ForEach(PictureModel.allCases, id: \.self) {
                    Text("\($0.title) · \(ProviderChoices.title($0.provider.rawValue))").tag($0.rawValue)
                }
            }
            .fixedSize()
            Text("Pictures need an API key from \(labs). A ChatGPT plan does not make them.")
                .font(.callout).foregroundStyle(StudioStyle.supportingText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var labs: String {
        PictureModel.labs.map(\.lab).formatted(.list(type: .or))
    }

    private static let mixed = "mixed"

    private var saved: Set<String?> {
        _ = revision
        return Set(PicturePurpose.all.map { session.preferences.string(forKey: $0.preference) })
    }

    private var choice: Binding<String> {
        Binding(
            get: { saved.count > 1 ? Self.mixed : saved.first.flatMap(\.self) ?? "" },
            set: { value in
                guard !session.demoMode, value != Self.mixed else { return }
                for purpose in PicturePurpose.all {
                    if value.isEmpty {
                        session.preferences.removeObject(forKey: purpose.preference)
                    } else {
                        session.preferences.set(value, forKey: purpose.preference)
                    }
                }
                revision += 1
            }
        )
    }

    private var summary: String {
        if saved.count > 1 { return "Depends on what you are making" }
        let usable = PictureModel.allCases.filter {
            connected.contains(ModelAccount(rawValue: $0.provider.rawValue))
        }
        let chosen = saved.first.flatMap(\.self).flatMap(PictureModel.init)
        guard let model = chosen.flatMap({ usable.contains($0) ? $0 : nil }) ?? usable.first else {
            return "Not connected · Add an API key from \(labs)"
        }
        return "\(model.title) · \(ProviderChoices.title(model.provider.rawValue))"
    }
}

/// The Cockpit's own writer setting, kept with the open film.
private struct CockpitWriterRow: View {
    @Bindable var session: StudioSession
    @Binding var expanded: Bool
    @State private var run: H3CockpitRun?

    var body: some View {
        ModelRowFrame(title: ModelJob.cockpitWriter.title, summary: summary, notes: notes, expanded: $expanded) {
            if let run = current, let field = run.field(CockpitWriterPicker.fieldID) {
                CockpitWriterPicker(session: session, title: "Model", model: Binding(
                    get: { run.value(for: field)?.stringValue ?? "" },
                    set: { run.setValue(.string($0), for: field) }
                ))
                if !run.problem.isEmpty { Text(run.problem).font(.callout) }
            } else {
                Text("Open a film to change it.")
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
            }
        }
        .task(id: session.project?.directory) {
            guard session.cockpit == nil, let project = session.project else { return run = nil }
            run = H3CockpitRun(project: project.directory, preferences: session.preferences, demo: session.demoMode)
        }
    }

    private var current: H3CockpitRun? {
        session.cockpit ?? run
    }

    private var summary: String {
        let chosen = current?.value(forID: CockpitWriterPicker.fieldID)?.stringValue
        let model = chosen ?? CockpitWriterPicker.defaultModel
        return "\(session.models.name(of: model, on: .openrouter)) · OpenRouter, set up on your ComfyUI server"
    }

    private var notes: [String] {
        ["Only for prompts written on your own ComfyUI server, from Cockpit. Kept with each film."]
    }
}
