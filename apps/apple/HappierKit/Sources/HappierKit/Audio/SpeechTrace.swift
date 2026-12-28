import Foundation

/// What happened while messages were read aloud, without a word of them: to know from afar why a reading
/// went quiet (the watch can't be looked at from the Mac).
public struct SpeechTrace: Equatable, Sendable {
    private static let limit = 120
    private static let troubles = ["halfway", "went silent", "output changed", "interrupted", "asleep", "app gone", "awake ended", "not awake",
                                   "stuck", "nothing for", "ran out", "gave up"]

    public private(set) var events: [String] = []

    public init(events: [String] = []) { self.events = events }

    public mutating func note(_ event: String, after seconds: Double) {
        events.append(String(format: "%.1f %@", seconds, event))
        if events.count > Self.limit { events.removeFirst(events.count - Self.limit) }
    }

    /// Something went wrong, or it was stopped before the end.
    public var isWorthReporting: Bool {
        events.contains { event in Self.troubles.contains { event.contains($0) } }
    }
}
