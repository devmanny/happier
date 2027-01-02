import Foundation

/// When to turn on the microphone the dictation keyboard asked for. Only an app in front may start
/// recording, and Happier gets there a moment after it's asked (on an iPad, its space slides in first):
/// the request waits for that, and a refusal on the way isn't the last word.
public struct KeyboardMicrophoneStart: Equatable, Sendable {
    public enum Step: Equatable, Sendable {
        case wait
        case start
        /// Ask again after this many seconds (`retryDue`).
        case retry(after: TimeInterval)
        /// It won't turn on: say so.
        case giveUp
    }

    /// Longer than this and nobody is waiting for it any more.
    public static let window: TimeInterval = 15

    private var asked: Date?
    /// A start is under way: whoever else asks meanwhile gets that one.
    private var starting = false

    public init() {}

    /// The keyboard asked, through the link that opens Happier or its command: both count as one.
    public mutating func asked(at now: Date = .now, inFront: Bool) -> Step {
        asked = now
        return inFront ? begin(at: now) : .wait
    }

    public mutating func cameToFront(at now: Date = .now) -> Step { begin(at: now) }

    /// The microphone didn't start.
    public mutating func refused(at now: Date = .now, inFront: Bool) -> Step {
        starting = false
        guard isWanted(at: now) else {
            asked = nil
            return .giveUp
        }
        return inFront ? .retry(after: 0.5) : .wait
    }

    public mutating func retryDue(at now: Date = .now, inFront: Bool) -> Step { inFront ? begin(at: now) : .wait }

    /// It's on, or it can't be: nothing is pending.
    public mutating func settled() {
        asked = nil
        starting = false
    }

    private mutating func begin(at now: Date) -> Step {
        guard !starting else { return .wait }
        guard isWanted(at: now) else {
            asked = nil
            return .wait
        }
        starting = true
        return .start
    }

    private func isWanted(at now: Date) -> Bool {
        asked.map { now.timeIntervalSince($0) < Self.window } ?? false
    }
}
