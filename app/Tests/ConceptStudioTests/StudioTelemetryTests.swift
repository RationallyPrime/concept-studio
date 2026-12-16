import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

@MainActor
final class ReportSpy: ReportTransport {
    var bodies: [Data] = []
    var didSend: (@MainActor () -> Void)?
    var responds = true
    var replies: [@MainActor @Sendable (Bool) -> Void] = []
    var cancellations = 0

    func send(_ body: Data, diagnostic _: Bool, completion: @escaping @MainActor @Sendable (Bool) -> Void)
        -> @MainActor () -> Void {
        bodies.append(body)
        replies.append(completion)
        didSend?()
        if responds { completion(true) }
        return { self.cancellations += 1 }
    }
}

@MainActor
struct StudioTelemetryTests {
    private enum Choice: CaseIterable { case unseen, off, on }

    private struct Envelope: Decodable { let resourceSpans: [Resource] }
    private struct Service: Decodable { let attributes: [Attribute] }
    private struct Resource: Decodable {
        let resource: Service
        let scopeSpans: [Scope]
    }

    private struct Scope: Decodable { let spans: [Span] }

    private struct Span: Decodable {
        let name: String
        let traceId: String
        let spanId: String
        let attributes: [Attribute]

        func text(_ key: String) -> String? {
            guard case let .string(value) = attributes.first(where: { $0.key == key })?.value["stringValue"]
            else { return nil }
            return value
        }
    }

    private struct Attribute: Decodable {
        let key: String
        let value: [String: Scalar]
    }

    private enum Scalar: Decodable, Equatable {
        case string(String), bool(Bool)

        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let bool = try? value.decode(Bool.self) {
                self = .bool(bool)
            } else {
                self = try .string(value.decode(String.self))
            }
        }
    }

    private func spans(_ spy: ReportSpy) throws -> [Span] {
        try spy.bodies.map { body in
            let envelope = try JSONDecoder().decode(Envelope.self, from: body)
            let resource = try #require(envelope.resourceSpans.first)
            #expect(resource.resource.attributes.map(\.key) == ["service.name", "service.version"])
            return try #require(resource.scopeSpans.first?.spans.first)
        }
    }

    @Test func consentGatesRealProjectOpenAndFailure() async throws {
        for choice in Choice.allCases {
            let suite = IsolatedDefaults()
            defer { suite.remove() }
            let spy = ReportSpy()
            let reports = StudioTelemetry(preferences: suite.defaults, transport: spy, diagnosticsEnabled: false)
            let root = temporaryTestDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let session = StudioSession(
                preferences: suite.defaults,
                secrets: MemorySecretStore(),
                demoDirectory: root.appendingPathComponent("demo"),
                adapterLibrary: makeLocalAdapterLibrary(in: root),
                computeURL: root.appendingPathComponent("compute.json"),
                telemetry: reports
            )
            reports.launch()
            #expect(reports.sharingEnabled && spy.bodies.isEmpty)
            if choice == .off { reports.setSharing(false) }
            if choice != .unseen { reports.continueFromSheet() }
            let folder = root.appendingPathComponent("private-fixture")
            _ = try ProductionProject.create(at: folder)
            session.openProject(url: folder)
            await session.task?.value
            #expect(session.production != nil)
            session.useDemo()
            await session.task?.value
            #expect(session.demoMode && session.project != nil)
            session.openProject(url: root.appendingPathComponent("missing-private-fixture"))
            await session.task?.value
            #expect(session.errorMessage != nil)
            if choice == .on {
                let sent = try spans(spy)
                #expect(sent.map(\.name) == ["App launched", "Project opened", "Project opened", "Operation failed"])
                #expect(sent[1].text("project_kind") == "production")
                #expect(sent[2].text("project_kind") == "demo")
                #expect(sent[3].text("operation") == "project")
                #expect(sent[3].text("error_type") == "CocoaError")
                #expect(!spy.bodies.contains { String(data: $0, encoding: .utf8)?.contains("private-fixture") == true })
            } else {
                #expect(spy.bodies.isEmpty)
            }
            #expect(reports.recentBodies == spy.bodies)
        }
    }

    @Test(arguments: [true, false])
    func b2ContinueDoesNotAcceptTermsOrChangeSharing(sharing: Bool) {
        let suite = IsolatedDefaults()
        defer { suite.remove() }
        suite.defaults.set(true, forKey: "betaReports.continued")
        if !sharing { suite.defaults.set(false, forKey: "betaReports.sharing") }
        let spy = ReportSpy()
        let reports = StudioTelemetry(preferences: suite.defaults, transport: spy, diagnosticsEnabled: false)
        reports.launch()
        #expect(!reports.hasAcceptedTerms)
        #expect(reports.sharingEnabled == sharing)
        reports.record(.projectOpened(.demo))
        reports.quit()
        #expect(spy.bodies.isEmpty)
    }

    @Test(arguments: [true, false], [true, false])
    func changedDocumentsWaitForContinueAndKeepTheSharingChoice(sharing: Bool, privacyOnly: Bool) throws {
        let suite = IsolatedDefaults()
        defer { suite.remove() }
        let spy = ReportSpy()
        func launch(version: Int) -> StudioTelemetry {
            let reports = StudioTelemetry(
                preferences: suite.defaults, transport: spy, diagnosticsEnabled: false,
                termsVersion: privacyOnly ? 1 : version, privacyVersion: privacyOnly ? version : 2
            )
            reports.launch()
            return reports
        }

        suite.defaults.set(privacyOnly ? 1 : 4, forKey: "ConceptStudio.acceptedTermsVersion")
        let first = launch(version: 4)
        #expect(!first.hasAcceptedTerms)
        first.setSharing(sharing)
        first.continueFromSheet()
        first.quit()
        let same = launch(version: 4)
        #expect(same.hasAcceptedTerms)
        same.quit()

        spy.bodies.removeAll()
        let next = launch(version: 5)
        #expect(!next.hasAcceptedTerms)
        #expect(next.sharingEnabled == sharing)
        next.record(.projectOpened(.demo))
        next.setSharing(true)
        next.record(.sceneExported(outcome: .succeeded))
        #expect(spy.bodies.isEmpty)

        next.continueFromSheet()
        #expect(next.hasAcceptedTerms)
        #expect(try spans(spy).map(\.name) == ["App launched"])
        #expect(launch(version: 5).hasAcceptedTerms)
    }

    @Test func wireVocabularyAndHistory() throws {
        let suite = IsolatedDefaults()
        defer { suite.remove() }
        let spy = ReportSpy()
        let reports = StudioTelemetry(preferences: suite.defaults, transport: spy, diagnosticsEnabled: false)
        reports.launch()
        reports.continueFromSheet()
        let events: [TelemetryEvent] = [
            .projectOpened(.demo), .trainingStep(.pods, model: .init(row: ModelTable.shared.defaultRow)),
            .captioningRun(provider: .google, images: 4, written: 3, failed: 1, critic: true),
            .rentalStarted(gpu: .h100, cloud: .secure, image: .training),
            .rentalEnded(gpu: .other, cloud: .community, image: .render, reason: .budget, seconds: 400),
            .trainingRunEnded(model: nil, outcome: .failed, seconds: 100),
            .renderSubmitted(route: .repair), .renderEnded(route: .repair, outcome: .succeeded, seconds: 20),
            .sceneExported(outcome: .succeeded), .operationFailed(operation: .project, error: .studio),
        ]
        for event in events {
            reports.record(event)
        }
        reports.quit()
        // Quit is handed off on the next launch, with the ending session's timestamp and identity.
        let next = StudioTelemetry(preferences: suite.defaults, transport: spy, diagnosticsEnabled: false)
        next.launch()
        let sent = try spans(spy)
        #expect(sent.count == events.count + 3)
        let vocabulary: [String: [String]] = [
            "App launched": [], "Project opened": ["project_kind"], "Training step reached": ["step", "base_model"],
            "Captioning run": ["provider", "image_count_bucket", "written", "failed", "critic"],
            "Rental started": ["gpu_type", "cloud", "image"],
            "Rental ended": ["gpu_type", "cloud", "image", "end_reason", "minutes_bucket"],
            "Training run ended": ["outcome", "minutes_bucket"], "Render submitted": ["route"],
            "Render ended": ["route", "outcome", "seconds_bucket"], "Scene exported": ["outcome"],
            "Operation failed": ["operation", "error_type"], "App quit": ["session_seconds"],
        ]
        let context = ["app.build", "os.version", "chip_family", "install_id", "session_id"]
        for event in sent {
            var allowed = try #require(vocabulary[event.name])
            if event.name == "App launched", event.text("previous_exit") != nil { allowed.append("previous_exit") }
            #expect(Set(event.attributes.map(\.key)) == Set(allowed + context))
            #expect(event.traceId.count == 32 && event.traceId.allSatisfy(\.isHexDigit))
            #expect(event.spanId.count == 16 && event.spanId.allSatisfy(\.isHexDigit))
            for field in event.attributes {
                #expect(field.value.count == 1)
                switch field.key {
                case "written", "failed", "app.build", "session_seconds":
                    guard case let .string(number) = field.value["intValue"] else {
                        Issue.record("Expected an OTLP integer for \(field.key)")
                        continue
                    }
                    #expect(Int(number) != nil)
                case "critic": #expect(field.value["boolValue"] == .bool(true))
                default: #expect(event.text(field.key) != nil)
                }
            }
        }
        #expect(sent[3].text("provider") == "google:")
        #expect(sent[3].text("image_count_bucket") == "2-9")
        #expect(next.recentBodies == Array(spy.bodies.suffix(12)))
        #expect(StudioTelemetry(preferences: suite.defaults, transport: nil).recentBodies == next.recentBodies)
    }

    @Test func higherInstalledBundleReportsOnceWithinAConsentingInterval() throws {
        let suite = IsolatedDefaults()
        defer { suite.remove() }
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let spy = ReportSpy()

        func launch(build: Int) throws -> StudioTelemetry {
            let app = root.appendingPathComponent("\(UUID()).app")
            let contents = app.appendingPathComponent("Contents")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            try PropertyListSerialization.data(
                fromPropertyList: ["CFBundleVersion": String(build), "CFBundlePackageType": "APPL"],
                format: .xml, options: 0
            ).write(to: contents.appendingPathComponent("Info.plist"))
            let bundle = try #require(Bundle(url: app))
            let reports = StudioTelemetry(
                preferences: suite.defaults, transport: spy, diagnosticsEnabled: false,
                context: TelemetryContext(bundle: bundle)
            )
            reports.launch()
            return reports
        }

        let first = try launch(build: 202_612_090_101)
        first.continueFromSheet()
        _ = try launch(build: 202_612_090_102)
        let same = try launch(build: 202_612_090_102)
        same.setSharing(false)
        let off = try launch(build: 202_612_090_103)
        off.setSharing(true)
        _ = try launch(build: 202_612_090_103)
        _ = try launch(build: 202_612_090_101)
        let updates = try spans(spy).filter { $0.name == "Update installed" }
        #expect(updates.count == 1)
        let fields = try #require(updates.first).attributes
        for (key, value) in [
            ("from_build", "202612090101"),
            ("to_build", "202612090102"),
            ("app.build", "202612090102"),
        ] {
            #expect(fields.first { $0.key == key }?.value == ["intValue": .string(value)])
        }
    }

    @Test func abruptExitCleanQuitAndIdentityAcrossLaunches() throws {
        let suite = IsolatedDefaults()
        defer { suite.remove() }
        let spy = ReportSpy()
        func launch() -> StudioTelemetry {
            let next = StudioTelemetry(preferences: suite.defaults, transport: spy, diagnosticsEnabled: false)
            next.launch()
            return next
        }
        let first = launch()
        first.continueFromSheet()
        let second = launch() // The first process never received applicationWillTerminate.
        second.quit()
        let third = launch()
        third.resetInstallID()
        third.record(.projectOpened(.adapter))
        let sent = try spans(spy)
        #expect(sent.count == 5)
        #expect(sent[0].text("previous_exit") == nil)
        #expect(sent[1].text("previous_exit") == "unclean")
        #expect(sent[3].text("previous_exit") == "clean")
        #expect(sent[0].text("install_id") == sent[3].text("install_id"))
        #expect(sent[3].text("install_id") != sent[4].text("install_id"))
        #expect(Set([sent[0], sent[1], sent[3]].compactMap { $0.text("session_id") }).count == 3)
        #expect(sent[1].text("session_id") == sent[2].text("session_id"))
    }

    @Test func pendingQuitIsConsumedOnceAndOptOutStartsANewReportingInterval() throws {
        let suite = IsolatedDefaults()
        defer { suite.remove() }
        let spy = ReportSpy()
        func next() -> StudioTelemetry {
            StudioTelemetry(preferences: suite.defaults, transport: spy, diagnosticsEnabled: false)
        }
        let first = next()
        first.launch()
        first.continueFromSheet()
        first.quit()
        #expect(try spans(spy).map(\.name) == ["App launched"])
        let second = next()
        second.launch()
        second.setSharing(false)
        let third = next()
        third.launch()
        third.record(.projectOpened(.demo))
        third.quit()
        let fourth = next()
        fourth.launch()
        fourth.setSharing(true)
        fourth.record(.sceneExported(outcome: .succeeded))
        let sent = try spans(spy)
        #expect(sent.map(\.name) == ["App launched", "App quit", "App launched", "Scene exported"])
        #expect(sent[0].text("session_id") == sent[1].text("session_id"))
    }

    @Test func disableCancelsPendingAndKeepsOnlyBodiesThatLeftTheMac() {
        let suite = IsolatedDefaults()
        defer { suite.remove() }
        let spy = ReportSpy()
        spy.responds = false
        let reports = StudioTelemetry(preferences: suite.defaults, transport: spy, diagnosticsEnabled: false)
        reports.launch()
        reports.continueFromSheet()
        reports.setSharing(false)
        #expect(spy.cancellations == 1)
        reports.setSharing(true)
        spy.replies[0](true)
        reports.record(.sceneExported(outcome: .failed))
        spy.replies[1](false)
        #expect(spy.bodies.count == 2)
        #expect(reports.recentBodies == [spy.bodies[0]])
    }
}
