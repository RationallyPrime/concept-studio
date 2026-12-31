import SwiftUI

/// The Cockpit's hosted prompt writer, chosen from the OpenRouter models that can read reference pictures.
struct CockpitWriterPicker: View {
    static let fieldID = "127.openrouter_model"
    /// The writer a film starts with, as the bundled graph has it.
    static var defaultModel: String {
        let address = H3CockpitFieldAddress(node: "127", input: "openrouter_model")
        return (try? H3CockpitGraph.bundled().value(at: address))?.stringValue ?? ""
    }

    let session: StudioSession
    let title: String
    @Binding var model: String
    @State private var refreshing = false
    @State private var problem: String?

    private var choices: [ProviderModelChoice] {
        ProviderModelCatalog.forCaptioning(
            session.providerModelChoices[session.providerModelCacheKey(for: "openrouter")] ?? [],
            includesVideo: false
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ProviderModelPicker(
                title: title, providerKind: "openrouter", model: $model, choices: choices,
                isRefreshing: refreshing, refresh: { Task { await refresh(reporting: true) } }
            )
            .labelsHidden().textFieldStyle(.roundedBorder)
            if let problem { Text(problem).font(.caption).foregroundStyle(.secondary) }
        }
        .task { if choices.isEmpty { await refresh(reporting: false) } }
    }

    /// Opening the screen lists the models when a key is saved. Only a click reports why it could not.
    private func refresh(reporting: Bool) async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        do {
            _ = try await session.refreshProviderModels(for: "openrouter")
            problem = nil
        } catch is CancellationError {
        } catch {
            if reporting { problem = StudioSession.describe(error) }
        }
    }
}
