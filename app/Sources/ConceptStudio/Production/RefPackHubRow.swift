import ShotsMedia
import SwiftUI

/// Where a built RefPack lives. A serverless render uploads a missing one itself; the button is
/// the same upload ahead of time.
struct RefPackHubRow: View {
    @Bindable var session: StudioSession
    let asset: ReferenceAssetRecord
    var disabled = false
    @State private var review: RefPackPublishing.Review?
    @State private var checking = false
    @State private var publishing = false
    @State private var publishedRepo: String?

    var body: some View {
        let pending = RefPackPublishing.pending(asset)
        let repo = publishedRepo ?? (pending.isEmpty ? asset.receipt.hubSources?.last?.repo : nil)
        let bytes = pending.reduce(0) { $0 + $1.bytes }
        let size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
        let blocked = disabled || session.busy || session.demoMode || session.huggingFace.isBusy
        HStack {
            if publishing {
                ProgressView().controlSize(.small)
                Text("Uploading to your private Hub repo…")
            } else if let repo {
                Label("On the Hub · \(repo)", systemImage: "checkmark.circle")
            } else if let review, review.files == pending, review.owner == session.huggingFace.username,
                      session.huggingFace.isConnected, !session.demoMode {
                VStack(alignment: .leading, spacing: 6) {
                    Text("\(asset.name) · \(bytes.formatted()) bytes")
                    Text("Private Hugging Face dataset")
                    Text("datasets/\(review.owner)/\(RefPackPublishing.repoName)")
                    Text(RefPackPublishing.mediaNotice(pending))
                    HStack {
                        Button("Cancel") { self.review = nil }
                        Button("Upload RefPack") {
                            upload(review)
                        }
                        .disabled(blocked)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            } else {
                Label("Only on this Mac · \(size)", systemImage: "internaldrive")
                Button("Publish to Hub") {
                    checking = true
                    Task {
                        defer { checking = false }
                        do {
                            review = try await .init(owner: session.refPackPublisher(), files: pending)
                        } catch {
                            session.errorMessage = StudioSession.describe(error)
                        }
                    }
                }
                .disabled(blocked || checking || pending.isEmpty)
                .help("Review the files and private Hugging Face destination before uploading.")
                if checking { ProgressView().controlSize(.small) }
            }
        }
        .font(.callout).foregroundStyle(StudioStyle.supportingText)
    }

    private func upload(_ approved: RefPackPublishing.Review) {
        // Session work, so closing the app asks first and cancels the upload before leaving.
        publishing = session.perform("Uploading \(asset.name) to your private Hub repo…") {
            defer { publishing = false }
            publishedRepo = try await session.publishRefPacks([(asset, approved.files)], approved: approved)
                .last?.repo
            session.message = "\(asset.name) is on the Hub."
        }
        if publishing { review = nil }
    }
}
