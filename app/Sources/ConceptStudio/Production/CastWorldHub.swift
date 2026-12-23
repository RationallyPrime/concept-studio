import ConceptCore
import SwiftUI

/// Sends a World to its private dataset on Hugging Face, or fetches one.
struct CastWorldHub: View {
    enum Purpose: Identifiable {
        case publish(WorldLibrary.World), check(WorldLibrary.World), fetch(WorldHubCommit?)

        var id: String {
            switch self {
            case let .publish(world): "publish" + world.id.uuidString
            case let .check(world): "check" + world.id.uuidString
            case .fetch: "fetch"
            }
        }
    }

    let session: StudioSession
    let purpose: Purpose
    let finished: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var repository = ""
    @State private var progress: String?
    @State private var task: Task<Void, Never>?
    @State private var problem: String?
    @State private var changedElsewhere = false
    @State private var proposal: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.title2.weight(.semibold))
            if let proposal {
                Text("Your change is waiting on Hugging Face. It joins the World when someone merges it there.")
                    .fixedSize(horizontal: false, vertical: true)
                Link("Open the pull request", destination: proposal)
            } else if !session.huggingFace.isConnected {
                StudioNotice("Connect Hugging Face in Settings first.", symbol: "person.crop.circle")
            } else {
                Text(explanation).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let fixedRepository {
                    LabeledContent("Dataset", value: fixedRepository)
                } else {
                    TextField("Dataset", text: $repository, prompt: Text("account/name")).disabled(task != nil)
                }
            }
            if let progress { Text(progress).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            if let problem { StudioNotice(problem, symbol: "exclamationmark.triangle") }
            HStack {
                if proposal == nil {
                    Button(task == nil ? "Cancel" : "Stop") { task == nil ? dismiss() : task?.cancel() }
                        .keyboardShortcut(.cancelAction)
                }
                Spacer()
                if task != nil { ProgressView().controlSize(.small) }
                Button(proposal == nil ? confirm : "Done") { proposal == nil ? run() : dismiss() }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                    .disabled(task != nil || !ready)
            }
        }
        .padding(24).frame(width: 460).interactiveDismissDisabled(task != nil)
        .onAppear {
            guard case let .publish(world) = purpose, let account = session.huggingFace.username else { return }
            repository = account + "/" + Self.datasetName(world.name)
        }
    }

    /// Hugging Face allows ASCII letters, digits and a few signs in a dataset's name.
    static func datasetName(_ name: String) -> String {
        let plain = name.applyingTransform(.toLatin, reverse: false)?
            .applyingTransform(.stripDiacritics, reverse: false) ?? name
        let words = plain.split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
        return words.isEmpty ? "World" : words.joined(separator: "-")
    }

    private var fixedRepository: String? {
        switch purpose {
        case let .publish(world), let .check(world): world.hub?.repo
        case let .fetch(commit): commit?.repo
        }
    }

    private var title: String {
        switch purpose {
        case let .publish(world): "Publish \(world.name)"
        case let .check(world): "Check for changes to \(world.name)"
        case .fetch: "Download a World"
        }
    }

    private var explanation: String {
        switch purpose {
        case .publish:
            "This uploads the characters, locations and artifacts to a private dataset, with their reference pictures, "
                + "RefPacks, imported adapters and chosen voices. Everyone who can open the dataset can see the "
                + "pictures, including pictures of real people. The build folders behind the RefPacks stay on this Mac."
        case .check:
            "A newer version is added to this Mac. Your films keep the version they have until you update them."
        case let .fetch(commit):
            commit == nil
                ? "Its newest version is added to this Mac, and any film can then use it."
                : "The exact version this film uses is added to this Mac."
        }
    }

    private var confirm: String {
        switch purpose {
        case .publish: changedElsewhere ? "Open a pull request" : "Publish"
        case .check: "Check"
        case .fetch: "Download"
        }
    }

    private var ready: Bool {
        session.huggingFace.isConnected && !session.demoMode
            && !(fixedRepository ?? repository).trimmingCharacters(in: .whitespaces).isEmpty
    }

    private func run() {
        let client = session.hubClient(), library = session.worldLibrary, purpose = purpose
        let repository = fixedRepository ?? repository
        let sending: WorldLibrary.Sending = changedElsewhere ? .pullRequest : .commit
        problem = nil
        let report: HubProgressHandler = { step in
            Task { @MainActor in progress = step.path }
        }
        task = Task {
            defer { task = nil; progress = nil }
            do {
                switch purpose {
                case let .publish(world):
                    proposal = try await library.publish(
                        world.id, to: repository, as: sending, client: client, onProgress: report
                    )
                case .check:
                    _ = try await library.download(from: repository, client: client, onProgress: report)
                case let .fetch(commit):
                    _ = try await library.download(
                        from: repository, commit: commit?.commit, client: client, onProgress: report
                    )
                }
                if var film = session.production {
                    try film.rememberWorldCommit(in: library)
                    if session.production?.id == film.id { session.production = film }
                }
                finished()
                if proposal == nil { dismiss() }
            } catch is CancellationError {
                problem = "Stopped."
            } catch HubError.conflict {
                changedElsewhere = true
                problem = "Someone changed this World on Hugging Face since your last download. Nothing was uploaded. "
                    + "You can open a pull request, so both changes can be merged there."
            } catch { problem = StudioSession.describe(error) }
        }
    }
}
