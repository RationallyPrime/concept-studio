import SwiftUI

struct BeforeYouStartSheet: View {
    let telemetry: StudioTelemetry
    let quit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Before you start").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 24).padding(.vertical, 16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(
                        "ConceptStudio is a Mac app for preparing pictures and clips, training adapters on them "
                            + "and rendering shots with them. This beta is provided as is under the MIT License."
                    )
                    Text(
                        "Training and rendering run on computers you rent from RunPod, through your own RunPod "
                            + "account. RunPod bills you directly. The budget cap, idle stop and quit warning "
                            + "are conveniences."
                    )
                    Text(
                        "Each model has its own licence. You accept that licence yourself, and you are responsible "
                            + "for following it."
                    )
                    Text(
                        "Your pictures, clips, captions, adapters and renders are yours. You are responsible for "
                            + "having the right to use the material you train on, including the consent of any person "
                            + "whose likeness you train an adapter on, and for what you make and publish with the app."
                    )
                    Divider()
                    Text(
                        "Captioning sends each picture or clip to the provider you choose. Your rented computer "
                            + "receives the files for the job you start on it. The reports carry a random install ID, "
                            + "not your name or your accounts."
                    )
                    SharingSwitch(telemetry: telemetry)
                    Text("Sharing can start when you press Continue. You can change this in Settings at any time.")
                        .font(.callout).foregroundStyle(StudioStyle.supportingText)
                    ReportContents()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 24).padding(.vertical, 16)
            }
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                BetaDocumentLinks()
                Text("By pressing Continue, you agree to version \(BetaDocument.termsVersion) of these terms.")
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
            }
            .padding(.horizontal, 24).padding(.top, 12)
            HStack {
                Spacer()
                Button("Quit", action: quit).keyboardShortcut("q")
                Button("Continue") { telemetry.continueFromSheet() }
                    .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                    .keyboardShortcut(.defaultAction)
            }.padding(.horizontal, 24).padding(.vertical, 14)
        }
        .frame(minWidth: 360, idealWidth: 570, minHeight: 300, idealHeight: 540)
        .instantPrintGround()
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
                Text(
                    didReset
                        ? "Install ID reset. Future reports use the new ID."
                        : "Give future reports from this Mac a new random ID."
                )
                .font(.callout).foregroundStyle(StudioStyle.supportingText)
            }
        }
    }
}

private struct SharingSwitch: View {
    let telemetry: StudioTelemetry

    var body: some View {
        Toggle("Share usage and crash reports", isOn: Binding(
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
