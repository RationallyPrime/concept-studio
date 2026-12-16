import Foundation

extension StudioPrompt {
    static func stopMessage(_ work: RunningWork) -> String {
        if let notice = work.serverlessNotice, !work.hasRunningPod { return notice }
        guard work.hasRunningPod else {
            return "Finished work is saved. Work still in progress will be cancelled first."
        }
        let price = work.hourlyRate.map { "It costs \(StudioMoney.format($0)) per hour" } ?? "It is still billing"
        let spend = work.spendIncludesReserve
            ? "estimated GPU spend is up to \(StudioMoney.format(work.spent)), including the offline reserve"
            : "it has used about \(StudioMoney.format(work.spent)) so far"
        var text = "\(price) and \(spend). "
            + (work.temporaryStorage.map { "Stop ends GPU billing. " + $0 + " " }
                ?? "Stop ends GPU billing; saved storage and the cloud GPU's disk remain. ")
            + "If the stop cannot be confirmed, ConceptStudio stays open so you can retry."
        if work.offerKeepRunning {
            if work.podWatchdogProtects, work.keepsRunningWhenIdle {
                text += "\n\nIf you keep it running, the cloud GPU keeps billing "
                    + "and can request a stop at the spending limit. "
                    + "You selected Keep running while idle, so it can stay on after training finishes."
            } else if work.podWatchdogProtects {
                text += "\n\nIf you keep it running, it keeps billing after ConceptStudio closes. "
                    + "The cloud GPU can request a stop at your spending or idle limit while the app is closed. "
                    + (work.temporaryStorage == nil ? "Stopping keeps your model on the GPU's disk. " : "")
                    + "Reopen ConceptStudio anytime to stop it early or collect outputs."
            } else {
                text += "\n\nIf you keep it running, it keeps billing after ConceptStudio closes. "
                    + "Your Mac's spending and idle limits are not enforced while the app is closed. "
                    + "ConceptStudio could not verify that the cloud GPU can stop itself. "
                    + "Reopen ConceptStudio to stop it."
            }
        }
        if work.offerKeepRunning, work.temporaryStorage != nil {
            text += "\n\nWhile ConceptStudio is closed, nothing is copied to this Mac. If the cloud GPU stops "
                + "then, anything not published to Hugging Face is deleted."
        }
        if let storage = work.retainedStorage { text += "\n\n" + storage }
        if let notice = work.serverlessNotice { text += "\n\n" + notice }
        return text
    }

    static func hours(_ value: Double) -> String {
        value < 1 ? "\(Int((value * 60).rounded())) minutes" : String(format: "%.1f hours", value)
    }
}
