import Foundation

/// Whether another app's audio (a video, music) stopped while Happier read a message, and after
/// which of Happier's own steps. Happier only ever asks iOS to mix or to lower other audio, so when
/// it stops instead this is the evidence of why: iOS says whether something else is playing and
/// nothing more, so it's asked over and over around each step.
///
/// A class, with its own clock: as a struct kept in the speaker, asking it for the time of a step
/// while adding that step was two accesses at once, and Swift closed the app (26 Dec 2026).
@MainActor
public final class OtherAudioWatch {
    /// Something Happier did to the audio session, and how the session was right after.
    public struct Step: Sendable, Equatable {
        public let name: String
        /// Seconds since the reading started, as every time here.
        public let at: Double
        public let category: String
        public let options: [String]
        public let route: [String]

        public init(name: String, at seconds: Double, category: String, options: [String], route: [String]) {
            self.name = name
            at = seconds
            self.category = category
            self.options = options
            self.route = route
        }
    }

    private let wasPlaying: Bool
    private let clock: () -> Double
    private var steps: [Step] = []
    private var stopped: (at: Double, after: String?)?
    private var resumedAt: Double?

    /// `othersPlaying`: before Happier touched the session.
    public init(othersPlaying: Bool, seconds: (() -> Double)? = nil) {
        wasPlaying = othersPlaying
        let start = ContinuousClock.now
        clock = seconds ?? { (ContinuousClock.now - start) / .seconds(1) }
    }

    /// Since the reading started.
    public var seconds: Double { clock() }

    public func note(_ step: Step) { steps.append(step) }

    public func sample(othersPlaying: Bool, at seconds: Double) {
        guard wasPlaying else { return }
        if stopped == nil {
            if !othersPlaying { stopped = (seconds, steps.last?.name) }
        } else if resumedAt == nil, othersPlaying {
            resumedAt = seconds
        }
    }

    /// For `happier diagnostics pull`; nil unless other audio was playing and stopped.
    public func report() -> Data? {
        guard let stopped else { return nil }
        let report: JSONValue = [
            "kind": "otherAudioStopped",
            "stoppedAt": .number(stopped.at),
            "stoppedAfter": stopped.after.map(JSONValue.string) ?? .null,
            "resumedAt": resumedAt.map(JSONValue.number) ?? .null,
            "steps": .array(steps.map { step in
                ["name": .string(step.name), "at": .number(step.at), "category": .string(step.category),
                 "options": .array(step.options.map(JSONValue.string)), "route": .array(step.route.map(JSONValue.string))]
            }),
        ]
        return try? JSONEncoder().encode(report)
    }
}
