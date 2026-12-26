import Foundation

/// What the Apple Watch needs for the walkie-talkie: who receives it now, and whom else it can be
/// pointed at with the crown.
public struct WalkieContext: Codable, Equatable, Sendable {
    public struct Choice: Codable, Equatable, Sendable, Identifiable {
        public let sessionId: String
        public let title: String
        public let agentId: String?
        public var id: String { sessionId }

        public init(sessionId: String, title: String, agentId: String?) {
            self.sessionId = sessionId
            self.title = title
            self.agentId = agentId
        }
    }

    /// Enough to turn through with the crown.
    public static let maxChoices = 15
    private static let key = "happier.walkie.v1"

    public let targetId: String?
    /// The most recent conversations, and the receiver wherever it is in the list.
    public let choices: [Choice]
    /// Whether the iPhone knows which computer transcribes (Oído's).
    public let hasComputer: Bool

    public var target: Choice? { choices.first { $0.sessionId == targetId } }

    /// `sessions` in the order the app lists them. A receiver that was archived or deleted is none.
    public init(targetId: String?, sessions: [Session], hasComputer: Bool) {
        let open = sessions.filter { $0.archivedAt == nil }
        let target = open.first { $0.id == targetId }
        var chosen = Array(open.prefix(Self.maxChoices))
        if let target, !chosen.contains(where: { $0.id == target.id }) { chosen[chosen.count - 1] = target }
        self.targetId = target?.id
        choices = chosen.map { Choice(sessionId: $0.id, title: $0.title, agentId: $0.agentId) }
        self.hasComputer = hasComputer
    }

    /// Signed out: nobody to talk to.
    public static let none = WalkieContext(targetId: nil, sessions: [], hasComputer: false)

    /// What to leave the watch now: `saved`, the last one, stands in for what isn't loaded yet
    /// (`settings` nil, or no sessions right after launch), so a launch doesn't undo the receiver.
    public static func current(settings: AccountSettings?, sessions: [Session], loaded: Bool, hasComputer: Bool,
                               saved: WalkieContext?) -> WalkieContext? {
        guard loaded else { return saved }
        return WalkieContext(targetId: settings.map(\.walkieSessionId) ?? saved?.targetId, sessions: sessions, hasComputer: hasComputer)
    }

    private init(targetId: String?, choices: [Choice], hasComputer: Bool) {
        self.targetId = targetId
        self.choices = choices
        self.hasComputer = hasComputer
    }

    /// Picked on the watch, before the iPhone confirms it. Unchanged for a conversation it can't pick.
    public func aimed(at sessionId: String) -> WalkieContext {
        guard choices.contains(where: { $0.sessionId == sessionId }) else { return self }
        return WalkieContext(targetId: sessionId, choices: choices, hasComputer: hasComputer)
    }

    public static func load(from defaults: UserDefaults? = UserDefaults(suiteName: AttentionSnapshot.appGroup)) -> WalkieContext? {
        defaults?.data(forKey: key).flatMap { try? JSONDecoder().decode(WalkieContext.self, from: $0) }
    }

    public func save(to defaults: UserDefaults? = UserDefaults(suiteName: AttentionSnapshot.appGroup)) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults?.set(data, forKey: Self.key)
    }
}

/// One thing said with the walkie-talkie, on its way from the watch to the iPhone
/// (`WCSession.transferFile`) and from there to the computer that transcribes it. It carries the
/// conversation the watch showed when it was said, so changing the receiver afterwards doesn't
/// reroute it. As with `OidoWatchRecording`, the file's name says everything about it.
public struct WalkieRecording: Equatable, Sendable {
    private static let metadataKey = "walkieRecording"
    private static let prefix = "walkie"

    public let id: String
    public let sessionId: String
    /// To the millisecond, as the name keeps it.
    public let startedAt: Date

    var startMs: Int64 { Int64((startedAt.timeIntervalSince1970 * 1000).rounded()) }

    /// Nil when `sessionId` couldn't be one: it ends up in a file name and in a command.
    public init?(sessionId: String, startedAt: Date, id: String = UUID().uuidString.lowercased()) {
        guard sessionId.wholeMatch(of: /[A-Za-z0-9_][A-Za-z0-9_\-]{0,127}/) != nil else { return nil }
        self.id = id
        self.sessionId = sessionId
        self.startedAt = Date(timeIntervalSince1970: (startedAt.timeIntervalSince1970 * 1000).rounded() / 1000)
    }

    /// `walkie_<startMs>_<id>_<sessionId>.m4a`.
    public var fileName: String { "\(Self.prefix)_\(startMs)_\(id)_\(sessionId).m4a" }

    /// Only a name this type writes, so nothing that could leave the folder it's saved in.
    public init?(fileName: String) {
        guard fileName.hasSuffix(".m4a") else { return nil }
        // At most three cuts: a session id may have underscores of its own.
        let parts = fileName.dropLast(4).split(separator: "_", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4, parts[0] == Self.prefix, let ms = Int64(parts[1]), ms >= 0,
              UUID(uuidString: parts[2]) != nil, parts[2] == parts[2].lowercased() else { return nil }
        self.init(sessionId: parts[3], startedAt: Date(timeIntervalSince1970: Double(ms) / 1000), id: parts[2])
    }

    public var metadata: [String: Any] { [Self.metadataKey: fileName] }

    public init?(metadata: [String: Any]?) {
        guard let name = metadata?[Self.metadataKey] as? String else { return nil }
        self.init(fileName: name)
    }
}

/// The walkie-talkie's button: hold it to talk and let go to send; or tap it to talk hands-free
/// until the next tap, for something long. The Action button can't be held, so it does the latter.
public struct WalkieButton: Equatable, Sendable {
    public enum Action: Equatable, Sendable { case start, send }

    /// Let go sooner than this and it was a tap.
    static let tapSeconds = 0.35

    public private(set) var isTalking = false
    public private(set) var isHandsFree = false
    private var pressedAt: Double?

    public init() {}

    public mutating func pressed(at time: Double) -> Action? {
        guard !isTalking else {
            reset()
            return .send
        }
        isTalking = true
        pressedAt = time
        return .start
    }

    public mutating func released(at time: Double) -> Action? {
        guard let pressedAt else { return nil }
        self.pressedAt = nil
        guard time - pressedAt >= Self.tapSeconds else {
            isHandsFree = true
            return nil
        }
        reset()
        return .send
    }

    public mutating func toggled() -> Action {
        let action: Action = isTalking ? .send : .start
        reset()
        isTalking = action == .start
        isHandsFree = isTalking
        return action
    }

    /// Cancelled, or the recording ended by itself.
    public mutating func reset() { self = WalkieButton() }
}
