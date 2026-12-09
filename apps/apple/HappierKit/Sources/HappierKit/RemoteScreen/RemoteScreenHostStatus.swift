import Foundation

/// What the helper last knew, written for the Mac app to show (the app is sandboxed and can't ask
/// macOS about another process's permissions). Lives in the App Group both share.
public struct RemoteScreenHostStatus: Codable, Equatable, Sendable {
    public enum Relay: String, Codable, Sendable {
        case connecting, registered, failed
    }

    public var pid: Int32
    public var hostVersion: String
    public var updatedAt: Date
    public var permissions: RemoteScreenPermissions
    public var relay: Relay
    /// The device watching now, if any.
    public var viewer: String?
    /// Why it can't serve (credentials, relay), for the settings screen.
    public var problem: String?
    /// The helper app, for the «+» panel of Privacy & Security.
    public var helperPath: String

    public init(pid: Int32, hostVersion: String, updatedAt: Date, permissions: RemoteScreenPermissions, relay: Relay,
                viewer: String?, problem: String?, helperPath: String) {
        self.pid = pid
        self.hostVersion = hostVersion
        self.updatedAt = updatedAt
        self.permissions = permissions
        self.relay = relay
        self.viewer = viewer
        self.problem = problem
        self.helperPath = helperPath
    }

    public static let fileName = "host-status.json"
    public static let folder = "RemoteScreen"
    /// The helper rewrites the file at least this often while it runs.
    public static let heartbeat: TimeInterval = 15
    /// Posted by the Mac app (no payload) after the user may have changed a permission: the helper
    /// checks again, and restarts if Screen Recording was missing (macOS only applies it to a new
    /// process, Phase 0).
    public static let recheckNotification = "com.devmanny.happier.screenhost.recheck"

    /// Written while the helper runs; older than two heartbeats means it isn't running.
    public func isFresh(at now: Date = .now) -> Bool { now.timeIntervalSince(updatedAt) <= Self.heartbeat * 2 }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> Self {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try decoder.decode(Self.self, from: data)
    }
}
