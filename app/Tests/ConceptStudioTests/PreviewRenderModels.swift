import ConceptCore
@testable import ConceptStudio
import SwiftUI
import Testing

extension PreviewRenderTests {
    /// The Models menu with a main account, jobs of their own and open rows, at Settings' narrowest and a wide width.
    @Test func renderModelsMenu() async throws {
        let environment = ProcessInfo.processInfo.environment
        let output = URL(
            fileURLWithPath: environment["CONCEPTSTUDIO_PREVIEW_OUTPUT"] ?? "/tmp/conceptstudio-offscreen-previews",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let session = makeTestSession(secrets: MemorySecretStore(["anthropic": "fixture-key"]))
        session.mainAccount = .anthropic
        session.modelTier = .small
        session.chooseAccount(ModelAccount(rawValue: "xai"), for: .writeShotPrompt)
        session.chooseAccount(.google, for: .describeReference)
        session.chooseAccount(.chatgpt, for: .reviewCut)
        var captures: [[String: String]] = []
        try await capture(
            "models",
            view: ModelsSettingsSection(
                session: session, failure: .constant(nil),
                opened: [.caption, .writeShotPrompt, .makePicture, .judgeReport, .cockpitWriter]
            )
            .padding(24).frame(maxHeight: .infinity, alignment: .top),
            output: output, filter: [], captures: &captures,
            renderSizes: [("narrow", CGSize(width: 640, height: 2300)), ("wide", CGSize(width: 1100, height: 2300))],
            settleFor: .milliseconds(300)
        )
        // All of Settings in one picture, to see Models among the accounts. Demo mode reads no real account.
        let demo = makeTestSession()
        demo.demoMode = true
        demo.gpu = makeIsolatedWorkspace(demoMode: true, preferences: demo.preferences)
        try await capture(
            "models-in-settings", view: StudioSettingsView(session: demo), output: output, filter: [],
            captures: &captures, renderSizes: [("narrow", CGSize(width: 640, height: 3600))],
            settleFor: .milliseconds(300)
        )
    }
}
