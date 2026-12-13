@testable import ConceptStudio
import Foundation
import MetricKit
import SwiftUI
import Testing
import XCTest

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

private final class BetaGateCrash: MXCrashDiagnostic {
    override var applicationVersion: String {
        "0.9"
    }

    override var signal: NSNumber? {
        11
    }

    override var exceptionType: NSNumber? {
        1
    }

    override var callStackTree: MXCallStackTree {
        BetaGateCrashTree()
    }
}

private final class BetaGateDiagnosticPayload: MXDiagnosticPayload {
    override var timeStampBegin: Date {
        Date(timeIntervalSinceReferenceDate: 100)
    }

    override var timeStampEnd: Date {
        Date(timeIntervalSinceReferenceDate: 110)
    }

    override var crashDiagnostics: [MXCrashDiagnostic]? {
        [BetaGateCrash()]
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

    @MainActor @Test func reportingOffEmitsZeroCrashOrUncleanExitReports() async {
        // Positive control: the same abrupt exit + crash payload emits reports when sharing is on.
        let onSuite = IsolatedDefaults()
        defer { onSuite.remove() }
        let onSpy = ReportSpy()
        let firstOn = StudioTelemetry(preferences: onSuite.defaults, transport: onSpy, diagnosticsEnabled: false)
        firstOn.launch()
        firstOn.continueFromSheet()
        let secondOn = StudioTelemetry(preferences: onSuite.defaults, transport: onSpy, diagnosticsEnabled: false)
        secondOn.launch()
        let sentCrash = XCTestExpectation(description: "Positive control crash diagnostic reached the transport")
        var fulfilledCrash = false
        onSpy.didSend = {
            guard !fulfilledCrash,
                  onSpy.bodies.contains(where: {
                      String(bytes: $0, encoding: .utf8)?.contains("Crash diagnostic") == true
                  })
            else { return }
            fulfilledCrash = true
            sentCrash.fulfill()
        }
        let onReceiver = StudioDiagnostics(since: Date(timeIntervalSinceReferenceDate: 50)) { secondOn.record($0) }
        onReceiver.didReceive([BetaGateDiagnosticPayload()])
        // Match StudioDiagnosticsTests: the full CI suite saturates MainActor/utility queues for >60s.
        #expect(await XCTWaiter.fulfillment(of: [sentCrash], timeout: 240) == .completed)

        // Sharing off: await diagnostic delivery into `secondOff.record` and check synchronously
        // that `record` scheduled neither an async diagnostic encoder nor a transport upload.
        let offSuite = IsolatedDefaults()
        defer { offSuite.remove() }
        let offSpy = ReportSpy()
        let firstOff = StudioTelemetry(preferences: offSuite.defaults, transport: offSpy, diagnosticsEnabled: false)
        firstOff.launch()
        firstOff.setSharing(false)
        firstOff.continueFromSheet()
        let secondOff = StudioTelemetry(preferences: offSuite.defaults, transport: offSpy, diagnosticsEnabled: false)
        secondOff.launch()
        #expect(!secondOff.hasPendingUploads)
        let delivered = XCTestExpectation(description: "MetricKit diagnostic reached StudioTelemetry.record")
        var scheduledAfterRecord = true
        let offReceiver = StudioDiagnostics(since: Date(timeIntervalSinceReferenceDate: 50)) { report in
            secondOff.record(report)
            scheduledAfterRecord = secondOff.hasPendingUploads
            delivered.fulfill()
        }
        offReceiver.didReceive([BetaGateDiagnosticPayload()])
        #expect(await XCTWaiter.fulfillment(of: [delivered], timeout: 240) == .completed)
        #expect(!scheduledAfterRecord)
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
