@testable import ConceptStudio
import Foundation
import MCP
import Testing

/// An AI app helping with setup asks the open window what is missing.
@MainActor struct SetupReportTests {
    private let path = NSTemporaryDirectory() + "setup-" + UUID().uuidString.prefix(8)

    private func studio(acceptedTerms: Bool) -> StudioSession {
        let telemetry = StudioTelemetry(preferences: isolatedPreferences(), transport: nil, diagnosticsEnabled: false)
        telemetry.launch()
        if acceptedTerms { telemetry.continueFromSheet() }
        return makeTestSession(telemetry: telemetry)
    }

    private func read(_ client: Client) async throws -> (report: SetupReport, text: String) {
        let result = try await client.callTool(name: "read", arguments: ["at": "setup"])
        let text = try #require(result.content.first?.textValue)
        try #require(result.isError != true, "\(text)")
        return try (JSONDecoder().decode(SetupReport.self, from: Data(text.utf8)), text)
    }

    @Test func anAgentReadsWhatIsMissingAndNeverSeesAKey() async throws {
        let session = studio(acceptedTerms: true)
        session.gpu.provider = RunPodProvider(key: "rpa_private", transport: FilmAccountFixture())
        session.filmAccounts.web = FilmAccountFixture()
        let server = await StudioConnector(recents: session.recents, window: path, patience: 300).makeServer()
        let client = Client(name: "Test agent", version: "1")
        let (clientSide, serverSide) = InMemoryTransport.makePair()
        try await server.start(transport: serverSide)
        try await client.connect(transport: clientSide)

        #expect(try await read(client).report == SetupReport.closed)
        session.openToAIApps(at: path)
        let (report, text) = try await read(client)
        let states = Dictionary(uniqueKeysWithValues: report.forAFirstTake.map { ($0.step, $0.state) })
        #expect(states["RunPod · Render and build RefPacks"] == .done)
        #expect(states["Open a film"] == .missing)
        #expect(!text.contains("rpa_private"))
    }

    @Test func nothingIsCheckedBeforeThePersonAcceptsTheTerms() async {
        let session = studio(acceptedTerms: false)
        let wire = NeverCalledTransport()
        session.gpu.provider = RunPodProvider(key: "rpa_private", transport: wire)
        session.filmAccounts.web = wire

        let report = await session.setupReport()

        #expect(report.forAFirstTake.map(\.state) == [.missing])
    }
}
