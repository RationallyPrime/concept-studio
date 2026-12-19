import CryptoKit
import Foundation

extension SceneEdit {
    /// Names one saved cut. Equal edits give the same revision whatever key order their file was written in.
    func revision() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try SHA256.hash(data: encoder.encode(self)).map { String(format: "%02x", $0) }.joined()
    }
}
