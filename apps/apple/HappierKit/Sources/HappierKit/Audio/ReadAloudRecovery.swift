import Foundation

/// When reading aloud has to start its sound again. A call, Siri or an alarm takes the app's audio session:
/// the voice stops halfway without ever saying it finished, so what arrives waits behind it for ever; and
/// the silence that keeps auto read running in the background stops too, so iOS suspends the app.
/// The microphone's counterpart is `MicrophoneRecovery`.
public struct ReadAloudRecovery: Sendable, Equatable {
    public enum Event: String, Sendable {
        case interruptionBegan
        /// Whether or not iOS says to resume: it reads because the user asked it to.
        case interruptionEnded
        /// The app came back to the front.
        case becameActive
        /// Media services were reset: every audio object must be rebuilt.
        case servicesReset
        /// The silence's engine stopped itself (headphones that came or went).
        case silenceStopped
        /// A message is being read, not paused, and nothing sounds.
        case voiceFoundStopped
    }

    public enum Action: Sendable, Equatable {
        case none
        /// The silence alone: the voice goes on by itself.
        case silence
        /// A new voice, from the word it had reached, and the silence.
        case restart
    }

    /// An interruption began and hasn't ended.
    private var interrupted = false

    public init() {}

    public mutating func handle(_ event: Event) -> Action {
        switch event {
        case .interruptionBegan:
            interrupted = true
            return .none
        case .interruptionEnded, .becameActive:
            // iOS doesn't promise an end for every interruption: coming back to the app stands in for it.
            guard interrupted else { return .none }
            interrupted = false
            return .restart
        case .servicesReset:
            interrupted = false
            return .restart
        case .silenceStopped:
            // Nothing can play yet during a call: its end brings the silence back too.
            return interrupted ? .none : .silence
        case .voiceFoundStopped:
            return .restart
        }
    }
}
