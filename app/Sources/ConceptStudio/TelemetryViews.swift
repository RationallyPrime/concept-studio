import SwiftUI

struct BeforeYouStartSheet: View {
    let telemetry: StudioTelemetry
    let quit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Before you start").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Text("ConceptStudio helps you train adapters and make scenes. You choose whether to share reports "
                    + "that help us see which features people use and where the app crashes.")
                    .foregroundStyle(StudioStyle.supportingText)
            }.padding(24)
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                SharingSwitch(telemetry: telemetry)
                Text("Sharing can start when you press Continue. You can change this in Settings at any time.")
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
            }.padding(24)
            ScrollView {
                ReportContents().padding(.horizontal, 24).padding(.bottom, 20)
            }
            Divider()
            HStack {
                Spacer()
                Button("Quit", action: quit).keyboardShortcut("q")
                Button("Continue") { telemetry.continueFromSheet() }
                    .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                    .keyboardShortcut(.defaultAction)
            }.padding(.horizontal, 24).padding(.vertical, 14)
        }
        .frame(width: 570, height: 510)
        .background(InstantPrint.ground)
    }
}

struct TelemetrySettingsSection: View {
    let telemetry: StudioTelemetry
    @State private var didReset = false

    var body: some View {
        StudioSection(title: "Beta reports") {
            SharingSwitch(telemetry: telemetry)
            DisclosureGroup("What is shared and what stays private") {
                ReportContents().padding(.top, 8)
            }
            DisclosureGroup("Show what was sent") {
                if telemetry.recentBodies.isEmpty {
                    Text("No recent reports.").foregroundStyle(StudioStyle.supportingText)
                } else {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(telemetry.recentBodies.indices.reversed(), id: \.self) { index in
                            if let body = String(data: telemetry.recentBodies[index], encoding: .utf8) {
                                Text(verbatim: body)
                                    .font(.system(.caption, design: .monospaced))
                                    .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Button("Reset install ID") {
                    telemetry.resetInstallID()
                    didReset = true
                }
                Text(didReset
                    ? "Install ID reset. Future reports use the new ID."
                    : "Give future reports from this Mac a new random ID.")
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
            }
        }
    }
}

private struct SharingSwitch: View {
    let telemetry: StudioTelemetry

    var body: some View {
        Toggle("Share anonymous usage and crash reports", isOn: Binding(
            get: { telemetry.sharingEnabled }, set: { telemetry.setSharing($0) }
        ))
        .toggleStyle(.switch).tint(StudioStyle.accent)
    }
}

private struct ReportContents: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Never sent").font(.headline).accessibilityAddTraits(.isHeader)
                Text(TelemetryDisclosure.neverSent).foregroundStyle(StudioStyle.supportingText)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("What is sent to Logfire in the US").font(.headline).accessibilityAddTraits(.isHeader)
                ForEach(TelemetryDisclosure.sent, id: \.title) { row in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.title).fontWeight(.semibold)
                        Text(row.fields).foregroundStyle(StudioStyle.supportingText)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}
