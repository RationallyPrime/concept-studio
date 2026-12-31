import ConceptCore
import SwiftUI

extension GPUWorkspace {
    /// The worker's read token belongs to the person's Hugging Face account, so changing RunPod keeps it.
    var renderTokenKey: String {
        H3VideoVariant.secret
    }

    /// Versions 1.0 to 1.3 filed the token under the RunPod key it was typed beside.
    func keepRenderToken() {
        let earlier = "\(H3VideoVariant.secret).\(runpodKeyFingerprint)"
        guard !runpodKeyFingerprint.isEmpty, let token = try? secrets.read(earlier), !token.isEmpty else { return }
        do {
            if try secrets.read(renderTokenKey)?.isEmpty != false {
                try secrets.save(token, account: renderTokenKey)
            }
            try secrets.save("", account: earlier)
        } catch { /* The earlier entry stays, and the next launch tries again. */ }
    }
}

extension StudioSession {
    /// Keeps the token on this Mac and gives it to the worker as a RunPod secret.
    func storeRenderToken(_ token: String, provider: RunPodProvider) async throws {
        guard !token.isEmpty else { return }
        try keyStore.save(token, account: gpu.renderTokenKey)
        try await provider.storeSecret(name: H3VideoVariant.secret, value: token)
    }

    /// Whether a typed token is still missing. Nil while Studio is reading the model's page.
    func needsRenderToken(for route: ServerlessRenderRoute, privateInputs: Bool, typed: String) -> Bool? {
        guard typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if privateInputs { return true }
        switch filmSetup(for: route).modelGate {
        case .open: return false
        case .gated: return true
        case .unchecked: return nil
        }
    }
}

/// The Hugging Face field of a paid review. It stays away when the job reads only open files.
struct RenderTokenField<Links: View>: View {
    let session: StudioSession
    let route: ServerlessRenderRoute
    let privateInputs: Bool
    @Binding var token: String
    var transport: any HTTPTransport = URLSessionTransport(timeout: 15)
    @ViewBuilder var links: Links

    var body: some View {
        let setup = session.filmSetup(for: route)
        // A stack keeps the check running when there is nothing to show.
        VStack(alignment: .leading, spacing: 14) {
            if privateInputs || setup.modelGate == .gated {
                Text("The worker gets a read token through your RunPod account.")
                SecureField("Hugging Face read token", text: $token)
                HStack(spacing: 16) {
                    Link("Render model access", destination: route.modelPageURL)
                    links
                    Link("Hugging Face tokens", destination: H3VideoVariant.tokenSettingsURL)
                }
                .font(.caption)
            } else if setup.modelGate == .unchecked {
                if case let .unknown(reason) = setup.states[.modelAccess] {
                    Text(reason).foregroundStyle(.secondary)
                    Button("Check again") { Task { await check(recheck: true) } }
                } else {
                    Text("Checking the model files…").foregroundStyle(.secondary)
                }
            }
        }
        .task(id: route.rawValue + session.gpu.runpodKeyFingerprint) { await check() }
    }

    private func check(recheck: Bool = false) async {
        await session.filmAccounts.refresh(session, route: route, transport: transport, recheck: recheck)
    }
}
