import ShotsMedia
import SwiftUI

/// Non-blocking H3 RefPack prompt participation summary shown in Cast review.
struct ShotCastReferenceUsageSummary: View {
    let report: ShotReferenceUsage.Report

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("H3 prompt references").font(.callout.weight(.semibold)).foregroundStyle(.secondary)
            if !report.tagProblems.isEmpty {
                ForEach(report.tagProblems, id: \.self) { problem in
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(InstantPrint.attentionText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !report.hasApprovedPrompt {
                Text("Write or approve the H3 prompt in Setup to see which references participate in the action.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !report.unaddressedGroups.isEmpty {
                let count = report.unaddressedGroups.count
                let noun = count == 1 ? "reference has" : "references have"
                let clipTokens = report.unaddressedTokens > 0 ? " (\(report.unaddressedTokens) tokens)" : ""
                let longTokens = report.unaddressedTokens > 0
                    ? " (up to \(report.unaddressedTokens) tokens per window)"
                    : ""
                let message = if report.isLongTake {
                    "\(count) loaded \(noun) no clear job in the approved shot text. Final long-take windows come "
                        + "from the beat prompts written at freeze (plus Setup's shared fields), so unaddressed "
                        + "groups only stay in every window\(longTokens) if none of those beats scopes them; "
                        + "rendering stays unblocked."
                } else {
                    "\(count) loaded \(noun) no clear job in the approved prompt. Still retained in this "
                        + "take\(clipTokens); rendering stays unblocked."
                }
                Label(message, systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(InstantPrint.attentionText)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Label(
                    "Every loaded H3 reference is addressed or bound in the approved prompt.",
                    systemImage: "checkmark.circle"
                )
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(report.groups) { entry in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(entry.nativeLabels.joined(separator: " · "))
                        .font(.caption.monospaced())
                        .foregroundStyle(.primary)
                    Text(entry.group.name)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 4)
                    if report.hasApprovedPrompt {
                        Text(entry.status.title)
                            .font(.caption2)
                            .foregroundStyle(entry.isUnaddressed ? InstantPrint.attentionText : InstantPrint.chipText)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(InstantPrint.chip, in: RoundedRectangle(cornerRadius: 4))
                    }
                }
            }
        }
    }
}

/// Per-asset H3 reference labels, subject/wearer binding, media role, and retention consequence in Cast review.
struct ShotCastGroupUsageDetail: View {
    let usages: [ShotReferenceUsage.GroupUsage]
    let hasApprovedPrompt: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(usages) { usage in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(usage.nativeLabels.joined(separator: " · "))
                            .font(.caption.monospaced().weight(.semibold))
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                        Text(usage.mediaRoleSummary)
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        if hasApprovedPrompt {
                            Text(usage.status.title)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(
                                    usage.isUnaddressed ? InstantPrint.attentionText : InstantPrint.chipText
                                )
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .background(InstantPrint.chip, in: RoundedRectangle(cornerRadius: 4))
                        }
                    }
                    Text(usage.subjectOrWearerSummary)
                        .font(.caption).foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(usage.retentionConsequence)
                        .font(.caption)
                        .foregroundStyle(
                            hasApprovedPrompt && usage.isUnaddressed ? InstantPrint.attentionText : .secondary
                        )
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(InstantPrint.chip.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
            }
        }
    }
}
