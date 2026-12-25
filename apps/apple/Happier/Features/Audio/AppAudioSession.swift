import AVFoundation
import HappierKit
import os

/// The one owner of the iPhone's audio session (`AVAudioSession`, shared by the whole app). Oído,
/// dictation and reading aloud say what they use it for; `AudioSessionUses` decides the
/// configuration, so one finishing never deactivates the session under another. Nothing else in
/// the app sets the category or activates the session. On the Mac there is no session: no-ops.
enum AppAudioSession {
    private static let log = Logger(subsystem: "dev.happier.apple", category: "audio-session")
    /// Held across the session calls too: two holders changing at once must apply in order.
    private static let lock = NSLock()
    nonisolated(unsafe) private static var uses = AudioSessionUses<ObjectIdentifier>()
    /// Called, on any thread, after the session restarted: what was playing through it stopped.
    nonisolated(unsafe) static var onRestart: (@Sendable () -> Void)?
    private static let restarts = DispatchQueue(label: "dev.happier.audio-restart", qos: .userInitiated)

    /// `holder` uses audio for `use` from now on: configures and activates the session. Returns
    /// whether the session restarts for it (`onRestart` says when it has).
    @discardableResult
    static func begin(_ use: AudioUse, by holder: AnyObject) throws -> Bool {
        try lock.withLock {
            switch uses.begin(use, by: ObjectIdentifier(holder)) {
            case .activate(let plan):
                do { try apply(plan, activate: true) } catch {
                    // Callers reading aloud go on without the session; say why sound may be missing.
                    log.error("audio session for \(String(describing: use), privacy: .public) failed: \(String(describing: error), privacy: .public)")
                    throw error
                }
            case .restart:
                restartSoon()
                return true
            case .deactivate, .keep:
                break
            }
            return false
        }
    }

    /// Ending and activating the session blocks for as long as the audio system takes, so it's done
    /// off the caller's thread, unless something since (the next message) wants other audio low.
    private static func restartSoon() {
        restarts.async {
            lock.withLock {
                guard uses.restartPending, let plan = uses.plan else { return }
                do { try restart(plan) } catch {
                    log.error("audio session restart failed: \(String(describing: error), privacy: .public)")
                }
            }
        }
    }

    /// Called with the lock held.
    private static func restart(_ plan: AudioSessionPlan) throws {
        #if os(iOS)
        do { try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) } catch {
            // Busy: auto read's silence was playing. The session ended all the same (AVAudioSession.h).
            log.notice("audio session restart: \(String(describing: error), privacy: .public)")
        }
        uses.restarted()
        defer { onRestart?() }
        try apply(plan, activate: true)
        #else
        uses.restarted()
        #endif
    }

    /// Registers `holder` without touching the session yet (the microphone activates it when its
    /// engine starts, with `activate()`). Returns whether the configuration changed.
    @discardableResult
    static func hold(_ use: AudioUse, by holder: AnyObject) -> Bool {
        lock.withLock {
            let before = uses.plan
            _ = uses.begin(use, by: ObjectIdentifier(holder))
            return uses.plan != before
        }
    }

    static func isHeld(by holder: AnyObject) -> Bool {
        lock.withLock { uses.isHeld(by: ObjectIdentifier(holder)) }
    }

    /// Applies the current configuration and activates the session (again after a call took it).
    static func activate() throws {
        try lock.withLock {
            guard let plan = uses.plan else { return }
            // The microphone is about to open on a session that lowered other audio: last chance to
            // raise it before it records.
            if uses.restartPending { try restart(plan) } else { try apply(plan, activate: true) }
        }
    }

    /// `holder` is done. The last one deactivates the session, letting other apps' audio back up.
    static func end(by holder: AnyObject) {
        lock.withLock {
            switch uses.end(by: ObjectIdentifier(holder)) {
            case .activate(let plan):
                do { try apply(plan, activate: false) } catch {
                    log.error("audio session reconfiguration failed: \(String(describing: error), privacy: .public)")
                }
            case .restart:
                restartSoon()
            case .deactivate:
                #if os(iOS)
                keepOffAirPlay(nil)
                do { try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) } catch {
                    // Busy: something still plays (the silence keeping auto read alive); it ends with it.
                    log.notice("audio session deactivation: \(String(describing: error), privacy: .public)")
                }
                #endif
            case .keep:
                break
            }
        }
    }

    private static func apply(_ plan: AudioSessionPlan, activate: Bool) throws {
        #if os(iOS)
        _ = watchRoute
        let session = AVAudioSession.sharedInstance()
        var options: AVAudioSession.CategoryOptions = []
        if plan.options.contains(.mixWithOthers) { options.insert(.mixWithOthers) }
        if plan.options.contains(.duckOthers) { options.insert(.duckOthers) }
        if plan.options.contains(.defaultToSpeaker) { options.insert(.defaultToSpeaker) }
        if plan.options.contains(.allowBluetoothA2DP) { options.insert(.allowBluetoothA2DP) }
        // Play-and-record for everything, reading aloud included (`AudioSessionPlan`): it never
        // follows a TV picked for AirPlay. Record-only left the speech synthesizer mute afterwards.
        try session.setCategory(.playAndRecord, mode: .default, options: options)
        // iOS otherwise mutes dictation's ready tone while the microphone is active.
        try session.setAllowHapticsAndSystemSoundsDuringRecording(true)
        if activate {
            do { try session.setActive(true) } catch {
                // iOS can refuse a session able to record while the app is in the background, and
                // there auto read lives on this session: without a microphone in use, go on with one
                // that only plays (it may follow AirPlay to a TV until the next activation).
                guard !uses.records else { throw error }
                log.notice("play-and-record refused, playing only: \(String(describing: error), privacy: .public)")
                try session.setCategory(.playback, mode: .default, options: options.intersection([.mixWithOthers, .duckOthers]))
                try session.setActive(true)
                return
            }
        }
        keepOffAirPlay(plan)
        #endif
    }

    #if os(iOS)
    /// Whether Happier moved its output to the iPhone's speaker (`keepOffAirPlay`).
    nonisolated(unsafe) private static var overridden = false

    /// A mirrored screen still takes play-and-record to the TV: while Happier speaks or dictates
    /// (`AudioSessionPlan.staysOffAirPlay`) its sound and the microphone move to the iPhone, so the
    /// reply isn't heard on the TV and the microphone isn't tied to the TV's output. iOS drops the
    /// override at the next route change (`watchRoute` decides again then); it's undone when
    /// Happier is done speaking or dictating. Called with the lock held; `nil` when nothing plays.
    private static func keepOffAirPlay(_ plan: AudioSessionPlan?) {
        let session = AVAudioSession.sharedInstance()
        let outputs = session.currentRoute.outputs
        let onAirPlay = outputs.contains { $0.portType == .airPlay }
        let ports = outputs.map(\.portType.rawValue).joined(separator: ",")
        do {
            if plan?.staysOffAirPlay == true {
                guard onAirPlay else { return }
                try session.overrideOutputAudioPort(.speaker)
                overridden = true
                log.notice("output was AirPlay (\(ports, privacy: .public)): moved to the iPhone's speaker")
            } else if overridden {
                overridden = false
                try session.overrideOutputAudioPort(.none)
                log.notice("output back to the route the user chose")
            }
        } catch {
            log.error("audio output override failed on \(ports, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }

    /// Mirroring that starts or headphones that come and go mid-reply: decide again. The notice is
    /// handed to a queue of its own rather than handled where it's posted, so the poster never
    /// waits on the lock (held across session calls). The override's own route change and
    /// Happier's category changes are already decided where they happen.
    private static let watchRoute: Void = {
        let queue = DispatchQueue(label: "dev.happier.audio-route")
        NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification,
                                               object: AVAudioSession.sharedInstance(), queue: nil) { note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init)
            guard reason != .override, reason != .categoryChange else { return }
            queue.async {
                lock.withLock {
                    guard let plan = uses.plan else { return }
                    keepOffAirPlay(plan)
                }
            }
        }
    }()
    #endif
}
