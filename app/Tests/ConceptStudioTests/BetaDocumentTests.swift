@testable import ConceptStudio
import Foundation
import MetricKit
import SwiftUI
import Testing

private final class BetaGateCrashTree: MXCallStackTree {
    override func jsonRepresentation() -> Data {
        Data(
            """
            {"callStacks":[{"callStackRootFrames":[{\
            "binaryUUID":"00000000-0000-0000-0000-000000000002","address":4096}]}]}
            """.utf8
        )
    }
}

struct BetaDocumentTests {
    /// A source symlink can work in a development checkout and break when the app is moved.
    @Test func theDistributedBundleContainsTheRepositoryTexts() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        for document in [BetaDocument.terms, .privacy, .license, .thirdPartyLicenses] {
            let bundled = document.url
            let kind = try bundled.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
            #expect(kind.isSymbolicLink != true && kind.isRegularFile == true)
            let original = try Data(contentsOf: repository.appending(path: document.rawValue))
            #expect(try Data(contentsOf: bundled) == original)
        }
    }

    @Test func bundledThirdPartyCreditsCoverEveryShippedDependency() throws {
        let credits = try String(contentsOf: BetaDocument.thirdPartyLicenses.url, encoding: .utf8)
        for dependency in ["Sparkle", "Yams", "ONNX Runtime", "Ubuntu Sans", "Blockout"] {
            #expect(credits.contains(dependency), "Missing third-party credit for \(dependency)")
        }
        let terms = try String(contentsOf: BetaDocument.terms.url, encoding: .utf8)
        let privacy = try String(contentsOf: BetaDocument.privacy.url, encoding: .utf8)
        #expect(terms.contains("privacy@sokrates.is"))
        #expect(privacy.contains("privacy@sokrates.is"))
        #expect(terms.contains("conveniences, not guarantees"))
    }

    @MainActor @Test func helpCreditsAndCloudGPUShowBundledLicencesAndCommunityCloudLimits() async throws {
        let help = ShotControls(content: StudioHelpView(page: .credits), size: CGSize(width: 720, height: 560))
        defer { help.close() }
        try await help.requireText("Bundled dependencies")
        try await help.requireText("Third-party licences")

        let workspace = GPUWorkspace(demoMode: true)
        let list = ShotControls(content: CloudGPUList(workspace: workspace), size: CGSize(width: 720, height: 420))
        defer { list.close() }
        try #require(await eventually(within: 5) {
            Self.containsText("only work while ConceptStudio is open and online", in: list.host)
        })
    }

    @MainActor @Test func reportingOffEmitsZeroCrashOrUncleanExitReports() {
        // MetricKit payload decoding is covered by StudioDiagnosticsTests; here we deliver a
        // prepared crash diagnostic synchronously to `record(_:)` so approval gating is isolated
        // from executor starvation under full-suite parallel load.
        let crash = TelemetryEvent.crash(
            stack: DiagnosticStack(BetaGateCrashTree()),
            signal: 11,
            exception: 1,
            origin: DiagnosticOrigin(version: "0.9", build: "1")
        )

        // Positive control: the same abrupt exit and crash report reach the transport when sharing is on.
        let onSuite = IsolatedDefaults()
        defer { onSuite.remove() }
        let onSpy = ReportSpy()
        let firstOn = StudioTelemetry(
            preferences: onSuite.defaults, transport: onSpy, diagnosticsEnabled: false, encodeDiagnosticsAsync: false
        )
        firstOn.launch()
        firstOn.continueFromSheet()
        let secondOn = StudioTelemetry(
            preferences: onSuite.defaults, transport: onSpy, diagnosticsEnabled: false, encodeDiagnosticsAsync: false
        )
        secondOn.launch()
        secondOn.record(crash)
        let sentBodies = onSpy.bodies.compactMap { String(bytes: $0, encoding: .utf8) }
        #expect(sentBodies.contains { $0.contains("App launched") && $0.contains("unclean") })
        #expect(sentBodies.contains { $0.contains("Crash diagnostic") })

        // Sharing off: the same abrupt exit and crash report schedule neither an encoder nor an upload.
        let offSuite = IsolatedDefaults()
        defer { offSuite.remove() }
        let offSpy = ReportSpy()
        let firstOff = StudioTelemetry(preferences: offSuite.defaults, transport: offSpy, diagnosticsEnabled: false)
        firstOff.launch()
        firstOff.setSharing(false)
        firstOff.continueFromSheet()
        let secondOff = StudioTelemetry(preferences: offSuite.defaults, transport: offSpy, diagnosticsEnabled: false)
        secondOff.launch()
        secondOff.record(crash)
        #expect(!secondOff.hasPendingUploads)
        #expect(!secondOff.sharingEnabled)
        #expect(offSpy.bodies.isEmpty)
        #expect(secondOff.recentBodies.isEmpty)
    }

    @MainActor private static func containsText(_ needle: String, in root: AnyObject) -> Bool {
        func search(_ element: AnyObject) -> Bool {
            if let label = element.accessibilityLabel?(), label.contains(needle) { return true }
            let value: Any? = element.accessibilityValue?()
            if let text = value as? String, text.contains(needle) { return true }
            for child in element.accessibilityChildren?() ?? [] where search(child as AnyObject) {
                return true
            }
            return false
        }
        return search(root)
    }
}
