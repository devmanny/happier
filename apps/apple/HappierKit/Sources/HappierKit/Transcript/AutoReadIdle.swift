import Foundation

/// When auto read goes to sleep by itself: after `limit` in the background with nothing to read and nothing on its
/// way. In the background the app stays awake only through silent audio and an open socket, which cost battery;
/// the foreground never counts, and coming back to it wakes auto read. It used to sleep after five minutes even
/// with the agent at work, whose next message was then not heard until the app was opened (Manny, Dec 2026).
public struct AutoReadIdle: Equatable, Sendable {
    /// An agent that ended its turn often comes back on its own (a test run, an upload, another session's answer).
    public static let defaultLimit: TimeInterval = 30 * 60

    public struct State: Equatable, Sendable {
        public var reading: Bool
        public var waiting: Int
        public var inBackground: Bool
        /// The agent is on a turn: what it says next is what the user is waiting to hear.
        public var working: Bool
        /// Something else keeps the app and its connection going (Oído listening): sleeping would save nothing.
        public var awakeAnyway: Bool

        public init(reading: Bool, waiting: Int, inBackground: Bool, working: Bool = false, awakeAnyway: Bool = false) {
            self.reading = reading
            self.waiting = waiting
            self.inBackground = inBackground
            self.working = working
            self.awakeAnyway = awakeAnyway
        }

        var isIdle: Bool { inBackground && !reading && waiting == 0 && !working && !awakeAnyway }
    }

    public let limit: TimeInterval
    private var idleSince: TimeInterval?
    /// Asleep: the keep-alive and the background connection are released until the foreground.
    public private(set) var isAsleep = false

    public init(limit: TimeInterval = Self.defaultLimit) {
        self.limit = limit
    }

    /// Records the state at `time` (seconds); idle time counts from the first idle moment.
    public mutating func note(_ state: State, at time: TimeInterval) {
        if !state.inBackground { isAsleep = false }
        if state.isIdle, !isAsleep {
            if idleSince == nil { idleSince = time }
        } else {
            idleSince = nil
        }
    }

    /// When auto read goes to sleep if nothing changes; nil while there is something to read.
    public var deadline: TimeInterval? { idleSince.map { $0 + limit } }

    /// Goes to sleep when the deadline has passed; true if it just did.
    public mutating func sleepIfDue(at time: TimeInterval) -> Bool {
        guard let deadline, time >= deadline else { return false }
        isAsleep = true
        idleSince = nil
        return true
    }
}
