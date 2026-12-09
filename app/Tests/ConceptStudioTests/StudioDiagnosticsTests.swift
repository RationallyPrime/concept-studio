@testable import ConceptStudio
import Foundation
import MetricKit
import Testing
import XCTest

private final class FixtureTree: MXCallStackTree {
    override func jsonRepresentation() -> Data {
        Data("""
        {"callStacks":[{"callStackRootFrames":[{
            "binaryUUID":"00000000-0000-0000-0000-000000000001",
            "binaryName":"/private-fixture/tool","address":16384,"offsetIntoBinaryTextSegment":32,
            "subFrames":[{"address":8192,"unknownField":"private-fixture"}]
        }]}]}
        """.utf8)
    }
}

private final class FixtureExceptionReason: MXCrashDiagnosticObjectiveCExceptionReason {
    override var composedMessage: String {
        "Failed to open /private-fixture/asset"
    }
}

/// The build that crashed, which differs from the build running the test.
private final class FixtureMetaData: MXMetaData {
    override var applicationBuildVersion: String {
        "41"
    }
}

private final class FixtureCrash: MXCrashDiagnostic {
    override var applicationVersion: String {
        "0.8.private-fixture.2"
    }

    override var metaData: MXMetaData {
        FixtureMetaData()
    }

    override var exceptionReason: MXCrashDiagnosticObjectiveCExceptionReason? {
        FixtureExceptionReason()
    }

    override var exceptionType: NSNumber? {
        3
    }

    override var signal: NSNumber? {
        6
    }

    override var callStackTree: MXCallStackTree {
        FixtureTree()
    }
}

private final class FixtureHang: MXHangDiagnostic {
    override var applicationVersion: String {
        "0.8.private-fixture.2"
    }

    override var metaData: MXMetaData {
        FixtureMetaData()
    }

    override var callStackTree: MXCallStackTree {
        FixtureTree()
    }
}

private final class FixturePayload: MXDiagnosticPayload {
    var begin = Date(timeIntervalSinceReferenceDate: 10)
    var end = Date(timeIntervalSinceReferenceDate: 20)
    var readCount = 0
    override var timeStampBegin: Date {
        begin
    }

    override var timeStampEnd: Date {
        end
    }

    override var crashDiagnostics: [MXCrashDiagnostic]? {
        readCount += 1
        return [FixtureCrash()]
    }

    override var hangDiagnostics: [MXHangDiagnostic]? {
        readCount += 1
        return [FixtureHang()]
    }
}

@MainActor
struct StudioDiagnosticsTests {
    @Test func aPayloadThatBeganBeforeConsentIsNeverRead() {
        let mixed = FixturePayload()
        let consented = FixturePayload()
        consented.begin = mixed.end
        consented.end = mixed.end.addingTimeInterval(6)
        let receiver = StudioDiagnostics(since: mixed.begin.addingTimeInterval(1)) { _ in }
        receiver.didReceive([mixed, consented])
        #expect(mixed.readCount == 0)
        #expect(consented.readCount == 2)
    }

    @Test func formattedExceptionAndFrameNamesStayOutOfForwardedCrashAndHang() async throws {
        let suite = IsolatedDefaults()
        defer { suite.remove() }
        let spy = ReportSpy()
        let telemetry = StudioTelemetry(preferences: suite.defaults, transport: spy, diagnosticsEnabled: false)
        telemetry.launch()
        telemetry.continueFromSheet()
        let start = spy.bodies.count
        let sent = XCTestExpectation(description: "Both MetricKit records reached the transport")
        sent.expectedFulfillmentCount = 2
        spy.didSend = { sent.fulfill() }
        let payload = FixturePayload()
        let receiver = StudioDiagnostics(since: payload.begin) { telemetry.record($0) }
        receiver.didReceive([payload])
        // The records reach the transport on the main actor, which the full suite keeps busy: on the CI
        // runner this test has taken 67 to 117 seconds. The wait ends as soon as both arrive, and the
        // bound stays under the watchdog's five minutes so a lost record fails here, by name.
        let result = await XCTWaiter.fulfillment(of: [sent], timeout: 240)
        #expect(result == .completed)
        let records = try spy.bodies.dropFirst(start).map { body in
            #expect(body.range(of: Data("private-fixture".utf8)) == nil)
            let envelope = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let resource = try #require((envelope["resourceLogs"] as? [[String: Any]])?.first)
            let scope = try #require((resource["scopeLogs"] as? [[String: Any]])?.first)
            return try #require((scope["logRecords"] as? [[String: Any]])?.first)
        }
        #expect(Set(records.compactMap { ($0["body"] as? [String: String])?["stringValue"] })
            == ["Crash diagnostic", "Hang diagnostic"])
        for record in records {
            let attributes = try #require(record["attributes"] as? [[String: Any]])
            func value(_ key: String, _ type: String) -> String? {
                let field = attributes.first { $0["key"] as? String == key }
                return (field?["value"] as? [String: String])?[type]
            }
            let crashed = (record["body"] as? [String: String])?["stringValue"] == "Crash diagnostic"
            // An alert on error severity must find a crash; a hang is a warning.
            #expect(record["severityNumber"] as? Int == (crashed ? 17 : 13))
            if crashed {
                #expect(value("signal", "intValue") == "6")
                #expect(value("exception_type", "intValue") == "3")
            }
            // The crashed build travels with the diagnostic; non-numeric parts of its version do not.
            #expect(value("origin_version", "stringValue") == "0.8.2")
            #expect(value("origin_build", "intValue") == "41")
            let tree = try #require(value("call_stack_tree", "stringValue"))
            let stack = try #require(JSONSerialization.jsonObject(with: Data(tree.utf8)) as? [String: Any])
            let thread = try #require((stack["callStacks"] as? [[String: Any]])?.first)
            let frame = try #require((thread["callStackRootFrames"] as? [[String: Any]])?.first)
            #expect(frame["binaryUUID"] as? String == "00000000-0000-0000-0000-000000000001")
            #expect(frame["offsetIntoBinaryTextSegment"] as? Int == 32)
            #expect(frame["address"] as? Int == 16384)
            #expect((frame["subFrames"] as? [[String: Int]]) == [["address": 8192]])
        }
    }
}
