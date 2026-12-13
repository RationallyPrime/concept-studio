import ShotsMedia
import SwiftUI

/// Where a built RefPack lives. A serverless render uploads a missing one itself; the button is
/// the same upload ahead of time.
struct RefPackHubRow: View {
    @Bindable var session: StudioSession
    let asset: ReferenceAssetRecord
    var disabled = false
    @State private var publishing = false
    @State private var publishedRepo: String?

    var body: some View {
        let pending = RefPackPublishing.pending(asset)
        let repo = publishedRepo ?? (pending.isEmpty ? asset.receipt.hubSources?.last?.repo : nil)
        let size = ByteCountFormatter.string(
            fromByteCount: Int64(pending.reduce(0) { $0 + $1.bytes }), countStyle: .file
        )
        HStack {
            if publishing {
                ProgressView().controlSize(.small)
                Text("Uploading to your private Hub repo…")
            } else if let repo {
                Label("On the Hub · \(repo)", systemImage: "checkmark.circle")
            } else {
                Label("Only on this Mac · \(size)", systemImage: "internaldrive")
                Button("Publish to Hub") {
                    publishing = true
                    Task {
                        do {
                            publishedRepo = try await session.publishRefPacks([(asset, pending)]).last?.repo
                        } catch {
                            session.errorMessage = StudioSession.describe(error)
                        }
                        publishing = false
                    }
                }
                .disabled(disabled || session.busy || session.demoMode)
                .help(
                    "Uploads \(size) to your private repo "
                        + "\(session.huggingFace.username ?? "your-name")/\(RefPackPublishing.repoName) for "
                        + "serverless renders. A RefPack holds recognisable pictures of what it shows."
                )
            }
        }
        .font(.callout).foregroundStyle(StudioStyle.supportingText)
        .task { if !session.demoMode, !session.huggingFace.isConnected { await session.huggingFace.load() } }
    }
}
