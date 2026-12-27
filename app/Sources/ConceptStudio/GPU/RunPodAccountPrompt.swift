import SwiftUI

extension RunPodProvider {
    static let signUpURL = URL(string: "https://runpod.io?ref=iuv49dxk")!
    static let apiKeysURL = URL(string: "https://console.runpod.io/user/settings")!
    static let signUpHelp = "Opens RunPod in your browser to create an account using ConceptStudio’s referral link."
    static let signUpBonus = "New to RunPod? Sign up with Google through this link. "
        + "RunPod adds bonus credit once you load $10."
}

struct RunPodSignUpLink: View {
    var body: some View {
        Link("Sign up for RunPod", destination: RunPodProvider.signUpURL)
            .foregroundStyle(StudioStyle.accent)
            .help(RunPodProvider.signUpHelp)
    }
}

struct RunPodAccountPrompt: View {
    var message: String? = "Add your RunPod API key in Settings to rent cloud GPUs and build RefPacks."

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let message {
                Text(message)
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 16) {
                SettingsLink { Text("Open Settings") }
                RunPodSignUpLink()
            }
        }
    }
}
