import Foundation

/// Turning Happier Screen's LaunchAgent on and off from the Mac app.
///
/// The Mac app is sandboxed, and macOS only lets a sandboxed app register a LaunchAgent whose
/// program is sandboxed too ("SMAppService target executable must be sandboxed because the app is
/// sandboxed"). Happier Screen can't be: it posts input and reads the CLI's credentials. So the
/// helper registers its own agent. The app leaves a request in the App Group and opens a new
/// instance of the helper (a sandboxed app can't pass it arguments); that instance applies the
/// request, writes the answer next to it and quits, and launchd starts the real helper.
public enum RemoteScreenAgent {
    /// The agent's plist, in `Happier Screen.app/Contents/Library/LaunchAgents`.
    public static let plistName = "com.devmanny.happier.screenhost.plist"
    /// The agent's launchd label. launchd puts it in the helper's `XPC_SERVICE_NAME`; an instance
    /// opened by the app gets `application.<bundle id>.…` there instead.
    public static let label = "com.devmanny.happier.screenhost"
    public static let requestFileName = "agent-request.json"
    public static let stateFileName = "agent-state.json"
    /// Older requests are ignored: the helper only acts on one the app just made.
    public static let requestMaxAge: TimeInterval = 60
    /// The app stops waiting for an answer after this long.
    public static let answerTimeout: TimeInterval = 15

    /// Whether this process is the helper launchd runs as the agent, from its `XPC_SERVICE_NAME`.
    /// The agent's label, or a label that extends it (a hand-made plist while debugging).
    public static func isAgentInstance(xpcServiceName: String?) -> Bool {
        guard let xpcServiceName else { return false }
        return xpcServiceName == label || xpcServiceName.hasPrefix(label + ".")
    }

    public struct Request: Codable, Equatable, Sendable {
        public enum Action: String, Codable, Sendable {
            case enable, disable
            /// Only report the status (the user may have changed it in Login Items).
            case check
        }

        public var id: UUID
        public var action: Action
        public var requestedAt: Date

        public init(id: UUID = UUID(), action: Action, requestedAt: Date = .now) {
            self.id = id
            self.action = action
            self.requestedAt = requestedAt
        }

        public func isFresh(at now: Date = .now) -> Bool {
            let age = now.timeIntervalSince(requestedAt)
            return age >= -5 && age <= RemoteScreenAgent.requestMaxAge
        }
    }

    public struct State: Codable, Equatable, Sendable {
        /// `SMAppService.Status`, as the helper saw it.
        public enum Status: String, Codable, Sendable {
            case notRegistered, enabled, requiresApproval, notFound
        }

        public var status: Status
        /// The request this answers, if any.
        public var answering: UUID?
        /// Why the request failed, for the settings screen.
        public var problem: String?
        public var updatedAt: Date

        public init(status: Status, answering: UUID?, problem: String?, updatedAt: Date = .now) {
            self.status = status
            self.answering = answering
            self.problem = problem
            self.updatedAt = updatedAt
        }

        /// On: launchd runs the helper, or will once the user approves it in Login Items.
        public var isOn: Bool { status == .enabled || status == .requiresApproval }
    }

    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return try encoder.encode(value)
    }

    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try decoder.decode(type, from: data)
    }
}
