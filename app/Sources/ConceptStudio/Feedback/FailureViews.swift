import AppKit
import SwiftUI

/// A failure where it happened. Studio's own plain sentences are shown as they are.
struct FailureNotice: View {
    let text: String
    var source = FailureSource.studio
    var cost: Double?

    init(_ text: String, source: FailureSource = .studio, cost: Double? = nil) {
        self.text = text
        self.source = source
        self.cost = cost
    }

    var body: some View {
        if let failure = FailureExplanation.of(text, from: source, cost: cost) {
            FailureSummary(failure: failure)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(InstantPrint.filterTrack, in: RoundedRectangle(cornerRadius: 6))
                .environment(\.colorScheme, .light)
                .foregroundStyle(InstantPrint.ink)
        } else {
            StudioNotice(text, symbol: "exclamationmark.triangle").textSelection(.enabled)
        }
    }
}

/// What happened, what it cost, what to do, a button when a setting fixes it, and the original text.
struct FailureSummary: View {
    let failure: FailureExplanation
    /// The sheet names the failure in its title, so it leaves it out here.
    var showsWhat = true
    var opened: () -> Void = {}
    @State private var showingDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if showsWhat {
                Label(failure.what, systemImage: "exclamationmark.triangle").font(.callout.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach([failure.charge?.sentence, failure.next].compactMap(\.self).filter { !$0.isEmpty }, id: \.self) {
                Text($0).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if failure.isUnknown { FailureExplainer(failure: failure.details, opened: opened) }
            HStack(spacing: 12) {
                if let fix = failure.fix { FailureFixButton(fix: fix, opened: opened) }
                if failure.isUnknown { ReportProblemButton() }
            }
            if failure.details != failure.what {
                DisclosureGroup("Details", isExpanded: $showingDetails) {
                    VStack(alignment: .leading, spacing: 8) {
                        ScrollView {
                            Text(verbatim: failure.details).font(.caption.monospaced())
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 110)
                        .fixedSize(horizontal: false, vertical: true)
                        Button("Copy details") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(failure.details, forType: .string)
                        }
                    }.padding(.top, 6)
                }.font(.callout)
            }
        }
    }
}

private struct ReportProblemButton: View {
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button("Report a problem…") { openURL(ProblemReport.current.issueURL) }
    }
}

struct FailureFixButton: View {
    let fix: FailureFix
    var opened: () -> Void = {}
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button(fix.title) {
            opened()
            switch fix {
            case let .settings(anchor):
                SettingsRouter.shared.requested = anchor
                openSettings()
            case .compute: StudioNavigator.shared.showCompute()
            case let .link(_, url): openURL(url)
            }
        }
    }
}

/// The window's version of a failure that has no screen of its own.
struct FailureSheet: View {
    let failure: FailureExplanation
    let done: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(failure.what).font(.title3.bold()).accessibilityAddTraits(.isHeader)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                ScreenHelpButton(screen: .failure)
            }
            FailureSummary(failure: failure, showsWhat: false, opened: done)
            HStack {
                Spacer()
                Button("Done", action: done).keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 480)
    }
}

/// Shows a message a screen could not place inline: a sheet for a failure, a plain alert for Studio's own words.
struct FailureAlerts: ViewModifier {
    @Binding var message: String?
    let title: String

    func body(content: Content) -> some View {
        content
            .alert(title, isPresented: Binding(
                get: { message.map { FailureExplanation.of($0) == nil } ?? false },
                set: { if !$0 { message = nil } }
            )) {
                Button("OK") { message = nil }
            } message: { Text(message ?? "") }
            .sheet(item: Binding(
                get: { message.flatMap { FailureExplanation.of($0) } },
                set: { if $0 == nil { message = nil } }
            )) { failure in
                FailureSheet(failure: failure) { message = nil }
            }
    }
}

extension View {
    func failureAlert(_ message: Binding<String?>, title: String = "Could not complete the operation") -> some View {
        modifier(FailureAlerts(message: message, title: title))
    }
}

/// The parts of Settings a failure or a notification can send someone to.
enum SettingsAnchor: Hashable {
    case setup, modelAccounts, models, huggingFace, runPod, notifications
}

@MainActor @Observable
final class SettingsRouter {
    static let shared = SettingsRouter()
    var requested: SettingsAnchor?
}

private struct ShowsRequestedSetting: ViewModifier {
    private let router = SettingsRouter.shared

    func body(content: Content) -> some View {
        ScrollViewReader { scroll in
            content
                .onAppear { show(in: scroll) }
                .onChange(of: router.requested) { show(in: scroll) }
        }
    }

    private func show(in scroll: ScrollViewProxy) {
        guard let anchor = router.requested else { return }
        // The sections may not be laid out on the pass that opens the window.
        Task { @MainActor in
            scroll.scrollTo(anchor, anchor: .top)
            router.requested = nil
        }
    }
}

extension View {
    /// On the Settings scroll view. Each section marks itself with `.id(SettingsAnchor…)`.
    func showsRequestedSetting() -> some View {
        modifier(ShowsRequestedSetting())
    }
}

/// Lets a button or a notification reach the main window, and Help reach a model.
@MainActor
final class StudioNavigator {
    static let shared = StudioNavigator()
    var showCompute: () -> Void = {}
    /// Nil until the window is up, so Help and failures offer no model before then.
    weak var session: StudioSession?
}
