import ConceptCore
import SwiftUI

/// The adapters a picture will load, before anything is sent.
struct StillAdapterReview: View {
    let project: ProductionProject
    let adapters: [TakeInput]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(adapters.count == 1 ? "Adapter" : "Adapters").font(.callout.bold())
            ForEach(adapters.indices, id: \.self) { index in
                let adapter = adapters[index]
                Text(Self.title(adapter, in: project)).font(.callout)
                Text(Self.place(adapter)).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Text("The worker reads adapters from Hugging Face with your read token.")
                .font(.caption).foregroundStyle(.secondary)
            if adapters.contains(where: { $0.publishedRepo == nil && ($0.hubSources ?? []).isEmpty }) {
                Text("One that is only on this Mac goes to your private Hugging Face storage. Studio asks first.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    static func summary(_ adapters: [TakeInput], in project: ProductionProject) -> String {
        adapters.map { title($0, in: project) }.joined(separator: " · ")
    }

    private static func title(_ adapter: TakeInput, in project: ProductionProject) -> String {
        let name = project.assets.first { $0.slug == adapter.slot }?.name ?? adapter.slot
        return "\(name)’s adapter at strength \((adapter.strength ?? 1).formatted())"
    }

    private static func place(_ adapter: TakeInput) -> String {
        if let source = adapter.hubSources?.first {
            return "\(source.repo) · \(source.path) · \(source.commit.prefix(7))"
        }
        return adapter.publishedRepo ?? (adapter.retainedPath as NSString).lastPathComponent
    }
}
