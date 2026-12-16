import ConceptCore
import SwiftUI

/// Asks the rented pod what it has installed, names what an LTX recipe still needs, and shows the price.
struct LTXPodCheck: View {
    private struct Check: Equatable {
        let quote: ProductionOperationQuote?
        let count: Int
    }

    let session: StudioSession
    let quote: ProductionOperationQuote?
    let work: String
    /// Nil until the pod has answered.
    let missing: [String]?
    let files: [String]
    let price: String
    let transport: URLSession
    @Binding var installed: JSONObject?
    @State private var failure: String?
    @State private var checks = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if quote == nil {
                Text("Rent a render pod with LTX-2.5 in Compute, then come back here.")
            } else if let failure {
                Text(failure).foregroundStyle(InstantPrint.attentionText)
            } else if let missing, missing.isEmpty {
                Text("This pod has every node and model file for \(work).")
                ForEach(files, id: \.self) { Text($0).font(.caption.monospaced()).textSelection(.enabled) }
            } else if let missing {
                Text("This pod cannot run \(work). It is missing:").foregroundStyle(InstantPrint.attentionText)
                ForEach(missing, id: \.self) { Text("• " + $0).font(.caption.monospaced()).textSelection(.enabled) }
            } else {
                Text("Checking the pod’s nodes and model files…")
            }
            if quote != nil, failure != nil || missing?.isEmpty == false {
                Button("Check again") { checks += 1 }
            }
            Text(price).font(.callout)
        }
        .task(id: Check(quote: quote, count: checks)) { await check() }
    }

    private func check() async {
        installed = nil
        failure = nil
        guard quote != nil, let endpoint = session.compute.rental.renderLease?.endpoint else { return }
        do {
            let info = try await CockpitComfyClient(baseURL: endpoint, session: transport).installedNodes()
            try Task.checkCancellation()
            installed = info
        } catch {
            if !Task.isCancelled { failure = StudioSession.describe(error) }
        }
    }
}
