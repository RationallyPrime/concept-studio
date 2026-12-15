import AppKit
import ConceptCore
import SwiftUI

struct ChatGPTSettingsSection: View {
    @Bindable var session: StudioSession
    private static let signInMark = Bundle.module.url(forResource: "chatgpt-logo-white", withExtension: "png")
        .flatMap { NSImage(contentsOf: $0) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if session.demoMode {
                Text("Close the demo to connect an account.")
                    .foregroundStyle(StudioStyle.supportingText)
            } else {
                savedAccounts
                HStack {
                    Button {
                        Task { await session.connectChatGPT() }
                    } label: {
                        HStack(spacing: 8) {
                            if let mark = Self.signInMark {
                                Image(nsImage: mark).renderingMode(.original).resizable()
                                    .frame(width: 21, height: 21).accessibilityHidden(true)
                            }
                            Text(session.chatGPT.isBusy ? "Connecting…" : "Continue with ChatGPT")
                        }
                    }
                    .buttonStyle(ChatGPTSignInButtonStyle())
                    .disabled(session.busy || session.chatGPT.isBusy)
                    .help(session.chatGPT.accounts.isEmpty
                        ? "Signs in through your browser; saved sessions stay in this Mac’s Keychain."
                        : "Add another ChatGPT account or workspace, or sign in again to the selected account.")
                    if session.chatGPT.isBusy {
                        ProgressView().controlSize(.small)
                        Button("Cancel") { session.chatGPT.cancelSignIn() }
                    }
                    Spacer()
                    ChatGPTUsageLink()
                }
                if let error = session.chatGPT.errorMessage {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .fixedSize(horizontal: false, vertical: true)
                } else if !session.chatGPT.message.isEmpty {
                    Text(session.chatGPT.message).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @ViewBuilder private var savedAccounts: some View {
        if !session.chatGPT.accounts.isEmpty {
            ChatGPTAccountPicker(session: session)
            if let account = session.chatGPT.selectedAccount {
                HStack {
                    Text(account.isSignedIn
                        ? (account.hasPlanPermission ? "Plan access enabled" : "Plan access not enabled")
                        : "Signed out")
                        .foregroundStyle(StudioStyle.supportingText)
                    Spacer()
                    Button(account.isSignedIn && !account.hasPlanPermission ? "Enable plan use" : "Sign in again") {
                        Task { await session.connectChatGPT(accountID: account.id) }
                    }
                    Button("Sign out") { Task { await session.chatGPT.signOut() } }
                        .disabled(!account.isSignedIn)
                }.disabled(session.busy || session.chatGPT.isBusy)
            }
        }
    }
}

struct ChatGPTAccountPicker: View {
    @Bindable var session: StudioSession

    var body: some View {
        Picker("ChatGPT account", selection: $session.chatGPT.selectedAccountID) {
            Text("Choose an account").tag(String?.none)
            ForEach(session.chatGPT.accounts) { account in
                Text(account.label).tag(Optional(account.id))
            }
        }
        .disabled(session.busy || session.chatGPT.isBusy)
    }
}

struct ChatGPTCaptioningControls: View {
    @Bindable var session: StudioSession

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Use OpenAI with", selection: $session.openAIUsesChatGPT) {
                Text("ChatGPT plan").tag(true)
                Text("OpenAI API credits").tag(false)
            }
            .disabled(session.busy)
            .help(
                "ChatGPT uses your plan or credits balance; the API choice uses separately billed OpenAI API credits."
            )
            if session.openAIUsesChatGPT {
                if session.demoMode {
                    Text("Demo uses fake models and stays offline.")
                } else {
                    ChatGPTAccountPicker(session: session)
                    if !session.chatGPTReady {
                        HStack {
                            Text("Connect ChatGPT and allow plan use in Settings.")
                            SettingsLink { Text("Open Settings") }
                        }
                    }
                    HStack {
                        Label(
                            session.chatGPTReady ? "Using ChatGPT plan" : "ChatGPT plan selected",
                            systemImage: "person.crop.circle"
                        )
                        Spacer()
                        ChatGPTUsageLink()
                        Button("Refresh models") { Task { await session.chatGPT.refreshModels() } }
                            .disabled(session.busy || !session.chatGPTReady)
                    }
                    if let error = session.chatGPT.errorMessage {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let issue = session.chatGPTConfigurationIssue {
                        Text(issue).fixedSize(horizontal: false, vertical: true)
                        Button("Use default model settings for ChatGPT") { session.useDefaultChatGPTSettings() }
                            .disabled(session.busy)
                        Text("Clears custom OpenAI settings for this run and selects native structured output. "
                            + "Your thinking-effort choices are kept.")
                            .font(.callout).foregroundStyle(StudioStyle.supportingText)
                    }
                }
            } else {
                Text("Save an OpenAI API key in Settings to use this route.")
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
            }
        }
    }
}

struct ChatGPTModelPicker: View {
    let title: String
    @Binding var model: String
    let models: [ChatGPTAvailableModel]

    var body: some View {
        Picker(title, selection: $model) {
            if !models.contains(where: { $0.slug == model }) {
                Text(model.isEmpty ? "Choose a model" : "\(model) · refresh or choose another").tag(model)
            }
            ForEach(models) { choice in
                Text(choice.displayName).tag(choice.slug)
            }
        }
    }
}

struct ChatGPTUsageLink: View {
    var body: some View {
        Link("Manage usage", destination: StudioSession.chatGPTUsageURL).foregroundStyle(StudioStyle.accent)
    }
}

struct ChatGPTSignInButtonStyle: ButtonStyle {
    static let lightBackground = Color.black
    static let darkBackground = Color(red: 0.067, green: 0.067, blue: 0.067)
    static let darkBorder = Color.white.opacity(0.38)

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 6)
        configuration.label
            .font(.body.weight(.medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(colorScheme == .dark ? Self.darkBackground : Self.lightBackground, in: shape)
            .overlay {
                if colorScheme == .dark {
                    shape.strokeBorder(Self.darkBorder, lineWidth: 1)
                }
            }
            .opacity(isEnabled ? (configuration.isPressed ? 0.85 : 1) : 0.45)
            .contentShape(shape)
    }
}

@MainActor
extension View {
    func chatGPTPlanNotice(_ session: StudioSession) -> some View {
        @Bindable var session = session
        return .alert("You’re using your ChatGPT plan", isPresented: $session.showChatGPTPlanNotice) {
            Button("Got it") { session.acknowledgeChatGPTPlan() }
        } message: {
            Text("Eligible OpenAI requests in ConceptStudio count toward your ChatGPT plan or credits balance. "
                + "Use Manage usage to review your allowance and set an app limit in ChatGPT settings.")
        }
    }
}
