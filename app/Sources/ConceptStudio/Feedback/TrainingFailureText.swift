import Foundation

extension GPUWorkspace {
    /// Studio's own finding about a failed run, or the last error line that run logged. Never the traceback,
    /// and never a line from an earlier attempt still in the same log.
    var trainingFailureText: String? {
        if let hubDownloadIssue { return hubDownloadIssue }
        guard monitoringCurrentRun, let result, result.runID == runID, result.state == .failed else { return nil }
        let lines = logs.split(whereSeparator: \.isNewline)
        guard let start = lines.lastIndex(where: {
            $0.hasPrefix("[launch_aitoolkit] wrote ") && $0.hasSuffix("/\(runID)/config.yaml")
        }) else { return nil }
        return lines[start...].last { line in
            line.range(
                of: "^[\\w.]*(Error|Exception):|out of memory|No space left on device",
                options: [.regularExpression, .caseInsensitive]
            ) != nil
        }.map(String.init)
    }
}
