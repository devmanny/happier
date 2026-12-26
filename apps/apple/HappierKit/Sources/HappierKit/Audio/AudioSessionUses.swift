import Foundation

/// What the app is using audio for. iOS gives an app one audio session; Oído, dictation and
/// reading aloud each say what they need and `AudioSessionUses` decides the one configuration.
public enum AudioUse: Sendable, Hashable {
    /// Oído, all day: other apps' audio keeps playing at its volume.
    case listening
    /// Dictating into a composer: other audio is lowered while it listens (when nothing else that
    /// mixes holds the session).
    case dictating
    /// Reading a message aloud: plays with the silent switch on; lowers other audio when asked.
    case reading(ducksOthers: Bool)
    /// The dictation keyboard's microphone, kept on in the background between takes (an app can't
    /// start recording from the background, so the keyboard's takes ride on this). Mixes like Oído.
    case standby

    public var records: Bool { self == .listening || self == .dictating || self == .standby }

    /// Whether this use alone would lower other apps' audio (`AudioSessionPlan.resolve` decides
    /// for all of them together).
    public var ducksOthers: Bool {
        switch self {
        case .dictating: true
        case .reading(let ducks): ducks
        case .listening, .standby: false
        }
    }

    /// Oído waits for a microphone that a call or another app holds and comes back by itself;
    /// a dictation take that can't open the microphone fails at once and says so.
    public var waitsForMicrophone: Bool { self == .listening }
}

/// The audio session's configuration, kept free of AVFoundation so it can be decided and tested
/// here. Play-and-record, in its default mode and without the AirPlay option, only while a
/// microphone is in use: from 26 Nov 2026 it also carried reading aloud alone, and a YouTube video
/// on the same iPhone then stopped for each message (Manny, 25-26 Dec), though every use mixes.
/// Playback follows AirPlay to a TV by itself; when it does, reading goes on in play-and-record,
/// which reaches a TV only if mirrored and can be moved back to the iPhone
/// (`AudioSessionUses.playbackReachedTV`).
public struct AudioSessionPlan: Sendable, Equatable {
    public struct Options: OptionSet, Sendable, Hashable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let mixWithOthers = Options(rawValue: 1 << 0)
        public static let duckOthers = Options(rawValue: 1 << 1)
        public static let defaultToSpeaker = Options(rawValue: 1 << 2)
        public static let allowBluetoothA2DP = Options(rawValue: 1 << 3)
    }

    public enum Category: Sendable, Equatable { case playAndRecord, playback }

    public var category: Category
    public var options: Options
    /// Happier is speaking or dictating. Play-and-record still follows a mirrored screen to the TV
    /// (Apple's category documentation), so while this is set and the output is AirPlay, the
    /// sound and the microphone are moved back to the iPhone. Oído or the keyboard's standby
    /// alone leave the route as the user chose it.
    public var staysOffAirPlay: Bool

    public init(category: Category = .playAndRecord, options: Options, staysOffAirPlay: Bool) {
        self.category = category
        self.options = options
        self.staysOffAirPlay = staysOffAirPlay
    }

    /// The configuration for everything in use at once; nil when nothing is.
    ///
    /// Other audio is lowered only while every use wants it. iOS lowers it when the session
    /// activates and raises it again only when the session ends, so Oído, which records all day,
    /// must never inherit a lowering: undoing it would mean ending the session under its recording
    /// (and, in the background, not getting it back). Without a microphone running, the session
    /// can restart to raise it (`AudioSessionUses.Change.restart`).
    ///
    /// `onTV`: playback alone sent Happier's sound to a TV.
    public static func resolve(_ uses: some Sequence<AudioUse>, onTV: Bool = false) -> AudioSessionPlan? {
        var any = false, ducks = true, ownSound = false, records = onTV
        for use in uses {
            any = true
            records = records || use.records
            ducks = ducks && use.ducksOthers
            switch use {
            case .dictating, .reading: ownSound = true
            case .listening, .standby: break
            }
        }
        guard any else { return nil }
        let others: Options = ducks ? .duckOthers : .mixWithOthers
        // Playback already uses the speaker and Bluetooth; iOS refuses those options on it.
        guard records else { return AudioSessionPlan(category: .playback, options: others, staysOffAirPlay: ownSound) }
        // Bluetooth headphones play in A2DP; the microphone stays the device's own (HFP would
        // drop music to call quality all day).
        return AudioSessionPlan(options: others.union([.defaultToSpeaker, .allowBluetoothA2DP]), staysOffAirPlay: ownSound)
    }
}

/// Who holds the audio session and for what. One holder leaving never deactivates the session
/// while another still uses it (dictation ending must not cut off Oído); the last one leaving does.
public struct AudioSessionUses<Holder: Hashable & Sendable>: Sendable {
    public enum Change: Sendable, Equatable {
        /// Configure the session this way and make sure it's active.
        case activate(AudioSessionPlan)
        /// As `activate`, but end the session first: other audio was lowered, this configuration
        /// leaves it alone, and iOS raises it only when the session ends. Whatever plays through the
        /// session stops and has to start again. Never asked for under a running microphone.
        case restart(AudioSessionPlan)
        /// Nobody uses audio any more: deactivate, letting other apps' audio back up.
        case deactivate
        /// Nothing to do.
        case keep
    }

    private var uses: [Holder: AudioUse] = [:]
    public private(set) var plan: AudioSessionPlan?
    /// Other audio is down since the session last activated.
    private var lowered = false
    /// Playback alone sent the sound to a TV since the session last started.
    private var onTV = false
    /// A restart was asked for and nothing since made it unnecessary.
    public private(set) var restartPending = false

    public init() {}

    public var isEmpty: Bool { uses.isEmpty }
    public func isHeld(by holder: Holder) -> Bool { uses[holder] != nil }
    public var records: Bool { uses.values.contains(where: \.records) }

    /// `holder` starts using audio for `use` (or switches to it). Always asks for activation: the
    /// session may have been deactivated by the system since (a call), and activating twice is harmless.
    public mutating func begin(_ use: AudioUse, by holder: Holder) -> Change {
        let recording = recorders
        uses[holder] = use
        return reconfigure(recordingBefore: recording) ?? .keep
    }

    /// The session, only playing, followed AirPlay to a TV: how to go on so that Happier's sound can
    /// be moved back, until the session ends or restarts. Nil when it already records.
    public mutating func playbackReachedTV() -> AudioSessionPlan? {
        guard plan?.category == .playback else { return nil }
        onTV = true
        plan = AudioSessionPlan.resolve(uses.values, onTV: true)
        return plan
    }

    /// The restart asked for happened: other audio is back up.
    public mutating func restarted() {
        lowered = false
        restartPending = false
        onTV = false
        plan = AudioSessionPlan.resolve(uses.values)
    }

    public mutating func end(by holder: Holder) -> Change {
        let recording = recorders
        guard uses.removeValue(forKey: holder) != nil else { return .keep }
        let previous = plan
        guard let change = reconfigure(recordingBefore: recording) else {
            restarted()
            return previous == nil ? .keep : .deactivate
        }
        return change == previous.map(Change.activate) ? .keep : change
    }

    private var recorders: Set<Holder> { Set(uses.filter(\.value.records).keys) }

    /// A holder that records both before and after this change has the microphone running; one
    /// joining hasn't opened it yet, and one leaving has already closed it.
    private mutating func reconfigure(recordingBefore: Set<Holder>) -> Change? {
        plan = AudioSessionPlan.resolve(uses.values, onTV: onTV)
        guard let plan else { return nil }
        let ducks = plan.options.contains(.duckOthers)
        lowered = lowered || ducks
        restartPending = lowered && !ducks && recorders.isDisjoint(with: recordingBefore)
        return restartPending ? .restart(plan) : .activate(plan)
    }
}
