import Darwin
import Foundation
import Security

/// Whether the process at the other end of the link is this same app.
///
/// The system names the process by its audit token, which can't be reused by another process the way a process ID
/// can. Its code signature must then meet this app's own designated requirement: for a released build, signed by the
/// same developer with the same bundle identifier. A connector left running through an update fails
/// this once its old file is deleted. Until then `WindowRequest.currentVersion` tells the two apart.
///
/// This proves which program is calling, not who started it. Any program of this user can start
/// `ConceptStudio mcp` itself and do what an AI app can: read films, ask for a budget, and use one it has the ID of.
/// It can't approve one this way.
enum LinkIdentity {
    static func isThisApp(_ socket: LinkSocket) -> Bool {
        var user = uid_t(), group = gid_t()
        guard getpeereid(socket.file, &user, &group) == 0, user == getuid(),
              let caller = code(of: socket), let requirement = ownRequirement else { return false }
        return SecCodeCheckValidity(caller, [], requirement) == errSecSuccess
    }

    private static func code(of socket: LinkSocket) -> SecCode? {
        var token = audit_token_t()
        var size = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(socket.file, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0 else { return nil }
        let data = withUnsafeBytes(of: &token) { Data($0) }
        var code: SecCode?
        let attributes = [kSecGuestAttributeAudit: data] as CFDictionary
        return SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess ? code : nil
    }

    private static var ownRequirement: SecRequirement? {
        var code: SecCode?
        var file: SecStaticCode?
        var requirement: SecRequirement?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &file) == errSecSuccess, let file,
              SecCodeCopyDesignatedRequirement(file, [], &requirement) == errSecSuccess else { return nil }
        return requirement
    }
}
