#if os(macOS)
import Foundation
import Security

/// Whether macOS still vouches for a running copy of Happier Screen.
///
/// macOS grants the helper its permissions as a signed program, and checks the running process
/// against the file it was started from. When that file changes under it (a cleaner thinning the
/// universal binary: CleanMyMac, 13 Dec 2026; an update copied over a running helper), the process
/// no longer checks out. `AXIsProcessTrusted` keeps answering yes, and the next time macOS reads the
/// permission again it drops every click and key the helper posts. Only a new process is trusted
/// again, so the helper asks this on each heartbeat and restarts when the answer turns to no.
public enum RemoteScreenHostProgram {
    /// The check `codesign --verify <pid>` makes: the process against its program file as it is
    /// on disk now. A process macOS can't find a program file for isn't trusted either.
    public static func isStillTrusted(pid: pid_t = getpid()) -> Bool {
        var code: SecCode?
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code else { return false }
        return SecCodeCheckValidity(code, [], nil) == errSecSuccess
    }
}
#endif
