import SwiftUI

struct ComputeStateDot: View {
    let state: ComputePresentation.State

    var body: some View {
        Circle().fill(color).frame(width: 8, height: 8).accessibilityHidden(true)
    }

    private var color: Color {
        switch state {
        case .unknown: InstantPrint.attention
        case .idle: InstantPrint.idleDot
        case .running: InstantPrint.developer
        case .preparing, .stopping: InstantPrint.frameItem
        default: InstantPrint.frameMuted
        }
    }
}

struct ComputeFooterLine: View {
    let session: StudioSession
    var didOpen: () -> Void = {}

    var body: some View {
        if let step = session.demoComputeStep {
            Button("Demo GPU · \(session.gpu.computerStatus)") {
                session.showTraining(step)
                didOpen()
            }
            .buttonStyle(.plain).foregroundStyle(InstantPrint.frameItem)
            .help("Open the simulated GPU. No charges.")
        } else if !session.demoMode {
            liveStatus
        }
    }

    private var liveStatus: some View {
        TimelineView(.periodic(from: .now, by: 5)) { context in
            let receipt = session.compute.presentation(at: context.date)
            let detail = detail(receipt)
            Button {
                guard session.flushShots() else { return }
                session.workspace = .compute
                didOpen()
                if receipt.state == .unknown { Task { await session.compute.reconcile() } }
            } label: {
                HStack(spacing: 8) {
                    ComputeStateDot(state: receipt.state)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) {
                            Text(receipt.state.rawValue).fontWeight(.semibold)
                            Text(detail)
                        }.fixedSize()
                        VStack(alignment: .leading, spacing: 2) {
                            Text(receipt.state.rawValue).fontWeight(.semibold)
                            Text(detail)
                        }.lineLimit(2)
                    }
                }
                .font(.system(size: 12.5)).monospacedDigit().foregroundStyle(InstantPrint.frameItem)
                .padding(.horizontal, 10).frame(minHeight: 34)
                .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(InstantPrint.frameRule) }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).help("Open Compute · \(detail)")
            .accessibilityLabel("Open Compute. \(receipt.state.rawValue). \(detail)")
        }
    }

    private func detail(_ receipt: ComputePresentation) -> String {
        var parts = [receipt.detail]
        if receipt.state == .preparing, let start = receipt.started {
            parts = ["billing since " + start.formatted(date: .omitted, time: .shortened) + ", not working yet"]
        }
        if !receipt.charge.isEmpty { parts.append(receipt.charge) }
        if receipt.state == .unknown {
            if let at = receipt.agentAt {
                parts.append("last agent report " + at.formatted(date: .omitted, time: .standard))
            } else if let at = receipt.providerAt {
                parts.append("last provider check " + at.formatted(date: .omitted, time: .standard))
            } else { parts.append("no agent report") }
            parts.append("Check now")
        }
        return parts.joined(separator: " · ")
    }
}

struct ComputeStopButton: View {
    let session: StudioSession
    var beforeStop: () -> Void = {}

    var body: some View {
        if session.hasStoppableCloudWork, !session.demoMode || session.gpu.demoMode {
            let compute = session.workspace == .compute && !session.gpu.demoMode && !session.compute.hasServerlessWork
            Button(session.isStoppingCloudWork ? "Stopping…" : compute ? "Stop pod now" : "Stop everything") {
                beforeStop()
                session.requestStopEverything()
            }
            .buttonStyle(PrintButtonStyle(kind: compute ? .primary : .secondary)).fixedSize(
                horizontal: true,
                vertical: false
            )
            .disabled(session.isStoppingCloudWork)
            .help(session.gpu.demoMode ? "Stop the simulation." : "Cancel waiting jobs and stop the cloud GPUs.")
            .padding(.horizontal, 8)
        }
    }
}

struct ComputeWindowFooter: View {
    let session: StudioSession
    let context: String
    var focusStudio: () -> Void = {}

    var body: some View {
        HStack {
            Text(context).font(.headline).foregroundStyle(InstantPrint.frameText)
            Spacer()
            ComputeFooterLine(session: session, didOpen: focusStudio)
            ComputeStopButton(session: session, beforeStop: focusStudio)
        }.padding(.horizontal, 24).frame(height: 64).background(InstantPrint.frame)
    }
}
