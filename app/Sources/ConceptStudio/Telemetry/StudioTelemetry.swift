import Foundation
import Observation

@MainActor @Observable
final class StudioTelemetry {
    static let shared = StudioTelemetry(preferences: .standard, transport: LogfireTransport.configured())

    private let context: TelemetryContext
    private let preferences: UserDefaults
    private let transport: (any ReportTransport)?
    private let documentVersions: [String: Int]
    private(set) var sharingEnabled: Bool
    private(set) var hasAcceptedTerms: Bool
    private var history: [(sequence: Int, body: Data)]
    var recentBodies: [Data] {
        history.map(\.body)
    }

    // periphery:ignore - tests check nothing is queued with it
    var hasPendingUploads: Bool {
        !pending.isEmpty
    }

    private var sequence: Int
    private var sessionID = UUID()
    private var installID: UUID
    private var launchedAt: Date?
    private var started: ContinuousClock.Instant?
    private var previousExit: TelemetryExit?
    private var diagnostics: StudioDiagnostics?
    private var consentID = UUID()
    private var pending: [UUID: @MainActor () -> Void] = [:]
    private let diagnosticsEnabled: Bool

    private enum Key {
        static let sharing = "betaReports.sharing"
        static let reviewedDocuments = "ConceptStudio.reviewedDocuments"
        static let since = "betaReports.consentSince"
        static let active = "betaReports.launchActive"
        static let build = "betaReports.lastBuild"
        static let quit = "betaReports.lastQuit"
        static let install = "betaReports.installID"
        static let history = "betaReports.recentBodies"
    }

    init(
        preferences: UserDefaults, transport: (any ReportTransport)?,
        diagnosticsEnabled: Bool = true, context: TelemetryContext = .current,
        termsVersion: Int = BetaDocument.termsVersion, privacyVersion: Int = BetaDocument.privacyVersion
    ) {
        documentVersions = [BetaDocument.terms.rawValue: termsVersion, BetaDocument.privacy.rawValue: privacyVersion]
        self.context = context
        self.preferences = preferences
        self.transport = transport
        self.diagnosticsEnabled = diagnosticsEnabled
        sharingEnabled = preferences.object(forKey: Key.sharing) as? Bool ?? true
        hasAcceptedTerms = preferences.dictionary(forKey: Key.reviewedDocuments) as? [String: Int] == documentVersions
        installID = preferences.string(forKey: Key.install).flatMap { UUID(uuidString: $0) } ?? UUID()
        let saved = preferences.array(forKey: Key.history) as? [Data] ?? []
        history = saved.enumerated().map { ($0.offset, $0.element) }
        sequence = saved.count
    }

    func launch() {
        guard launchedAt == nil else { return }
        launchedAt = Date()
        started = .now
        if let active = preferences.object(forKey: Key.active) as? Bool { previousExit = active ? .unclean : .clean }
        if transport == nil || !hasAcceptedTerms || !sharingEnabled {
            clearLaunchHistory()
        }
        if !hasAcceptedTerms { preferences.removeObject(forKey: Key.since) }
        startReporting()
    }

    private struct CleanQuit: Codable {
        let install: UUID
        let session: UUID
        let context: TelemetryContext
        let time: UInt64
        let seconds: Int
    }

    func quit() {
        guard let started else { return }
        if sharingEnabled, hasAcceptedTerms, transport != nil {
            preferences.set(false, forKey: Key.active)
            let quit = CleanQuit(
                install: installID,
                session: sessionID,
                context: context,
                time: OTLPReport.now,
                seconds: Int(started.duration(to: .now).components.seconds)
            )
            preferences.set(try? JSONEncoder().encode(quit), forKey: Key.quit)
        }
        self.started = nil
    }

    func continueFromSheet() {
        guard !hasAcceptedTerms else { return }
        hasAcceptedTerms = true
        preferences.set(documentVersions, forKey: Key.reviewedDocuments)
        startReporting()
    }

    func setSharing(_ enabled: Bool) {
        guard enabled != sharingEnabled else { return }
        sharingEnabled = enabled
        preferences.set(enabled, forKey: Key.sharing)
        if enabled {
            // Turning sharing back on mid-session does not replay the launch or anything missed.
            registerDiagnostics()
        } else {
            stopReporting()
        }
    }

    func resetInstallID() {
        stopReporting()
        installID = UUID()
        sessionID = UUID()
        preferences.set(installID.uuidString, forKey: Key.install)
        registerDiagnostics()
    }

    private func startReporting() {
        guard hasAcceptedTerms, sharingEnabled, started != nil, transport != nil else { return }
        if let data = preferences.data(forKey: Key.quit) {
            preferences.removeObject(forKey: Key.quit)
            if let quit = try? JSONDecoder().decode(CleanQuit.self, from: data), quit.install == installID {
                let report = OTLPReport(
                    .quit(seconds: quit.seconds),
                    install: quit.install,
                    session: quit.session,
                    context: quit.context,
                    time: quit.time
                )
                send(try? report.body(), id: UUID(), diagnostic: false)
            }
        }
        let previousBuild = preferences.object(forKey: Key.build) as? Int
        registerDiagnostics()
        record(.launch(previousExit))
        if let previousBuild, context.build > previousBuild {
            record(.updateInstalled(from: previousBuild, to: context.build))
        }
    }

    private func registerDiagnostics() {
        guard hasAcceptedTerms, sharingEnabled, launchedAt != nil, transport != nil else { return }
        preferences.set(context.build, forKey: Key.build)
        preferences.set(true, forKey: Key.active)
        preferences.set(installID.uuidString, forKey: Key.install)
        let since = preferences.object(forKey: Key.since) as? Date ?? Date()
        preferences.set(since, forKey: Key.since)
        guard diagnosticsEnabled else { return }
        let consent = consentID
        let subscriber = StudioDiagnostics(since: since) { [weak self] event in
            guard self?.consentID == consent else { return }
            self?.record(event)
        }
        diagnostics = subscriber
        subscriber.start()
    }

    private func stopReporting() {
        consentID = UUID()
        diagnostics?.stop()
        diagnostics = nil
        clearLaunchHistory()
        preferences.removeObject(forKey: Key.since)
        for cancel in pending.values {
            cancel()
        }
        pending.removeAll()
    }

    private func clearLaunchHistory() {
        previousExit = nil
        preferences.removeObject(forKey: Key.build)
        preferences.removeObject(forKey: Key.active)
        preferences.removeObject(forKey: Key.quit)
    }

    func record(_ event: TelemetryEvent) {
        guard hasAcceptedTerms, sharingEnabled, started != nil, transport != nil else { return }
        let report = OTLPReport(event, install: installID, session: sessionID, context: context)
        let id = UUID()
        if report.kind.isDiagnostic {
            let epoch = consentID
            let encoding = Task.detached(priority: .utility) { try? report.body() }
            pending[id] = { encoding.cancel() }
            Task {
                let body = await encoding.value
                guard epoch == consentID else { return }
                send(body, id: id, diagnostic: true)
            }
        } else {
            send(try? report.body(), id: id, diagnostic: false)
        }
    }

    private func send(_ body: Data?, id: UUID, diagnostic: Bool) {
        guard let body, let transport else { pending[id] = nil; return }
        let order = sequence
        sequence += 1
        pending[id] = {}
        let cancel = transport.send(body, diagnostic: diagnostic) { [weak self] received in
            guard let self else { return }
            pending[id] = nil
            guard received else { return }
            history.append((order, body))
            history = Array(history.sorted { $0.sequence < $1.sequence }.suffix(12))
            preferences.set(recentBodies, forKey: Key.history)
        }
        if pending[id] != nil { pending[id] = cancel }
    }
}
