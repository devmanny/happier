import Testing
@testable import HappierKit

/// One audio session and one microphone for Oído, dictation and reading aloud: who holds the
/// session decides its configuration, one holder leaving never switches it off under another, and
/// the microphone comes back by itself after a call or another app took it.
@Suite struct MicrophoneSharingTests {
    private let listening = AudioSessionPlan(options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP], staysOffAirPlay: false)
    private let dictating = AudioSessionPlan(options: [.duckOthers, .defaultToSpeaker, .allowBluetoothA2DP], staysOffAirPlay: true)
    /// Happier speaking or dictating over music it leaves at full volume.
    private let mixingOwnSound = AudioSessionPlan(options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP], staysOffAirPlay: true)
    /// Reading aloud with no microphone in use: a session that only plays.
    private let readingLow = AudioSessionPlan(category: .playback, options: [.duckOthers], staysOffAirPlay: true)
    private let readingMixed = AudioSessionPlan(category: .playback, options: [.mixWithOthers], staysOffAirPlay: true)

    // MARK: Audio session holders

    @Test func dictationEndingKeepsTheSessionOidoIsListeningOn() {
        var uses = AudioSessionUses<Int>()
        #expect(uses.begin(.listening, by: 1) == .activate(listening))
        // Oído's mixing wins over dictation's ducking: changing it would mean deactivating the
        // session under Oído's recording.
        #expect(uses.begin(.dictating, by: 2) == .activate(mixingOwnSound))
        #expect(uses.end(by: 2) == .activate(listening))
        #expect(uses.plan == listening)
    }

    @Test func theKeyboardsStandbyKeepsTheMicrophoneWithoutLoweringOtherAudio() {
        var uses = AudioSessionUses<Int>()
        // The app opened from the dictation keyboard keeps the microphone on for minutes in the
        // background: music keeps playing, and a take on top of it doesn't reconfigure the session
        // (in the background it couldn't be activated again).
        #expect(uses.begin(.standby, by: 1) == .activate(listening))
        #expect(uses.begin(.dictating, by: 2) == .activate(mixingOwnSound))
        #expect(uses.end(by: 2) == .activate(listening))
        #expect(uses.end(by: 1) == .deactivate)
        #expect(AudioUse.standby.records)
        #expect(!AudioUse.standby.waitsForMicrophone)
    }

    @Test func theLastHolderLeavingDeactivates() {
        var uses = AudioSessionUses<Int>()
        _ = uses.begin(.dictating, by: 1)
        #expect(uses.end(by: 1) == .deactivate)
        #expect(uses.plan == nil)
        #expect(uses.end(by: 1) == .keep)
    }

    @Test func dictationAloneLowersOtherAudioAsBefore() {
        var uses = AudioSessionUses<Int>()
        #expect(uses.begin(.dictating, by: 1) == .activate(dictating))
        // Oído starting meanwhile: its mixing applies from now on.
        #expect(uses.begin(.listening, by: 2) == .activate(mixingOwnSound))
        #expect(uses.end(by: 2) == .activate(dictating))
    }

    @Test func readingAloudUsesTheRecordingSessionWhileOidoListens() {
        var uses = AudioSessionUses<Int>()
        _ = uses.begin(.listening, by: 1)
        #expect(uses.begin(.reading(ducksOthers: true), by: 2) == .activate(mixingOwnSound))
        #expect(uses.end(by: 2) == .activate(listening))
        // Oído paused while reading: the session goes on, now only to play.
        _ = uses.begin(.reading(ducksOthers: false), by: 2)
        #expect(uses.end(by: 1) == .activate(readingMixed))
        #expect(uses.plan == readingMixed)
    }

    @Test func readingAloneDucksOrMixesAsAsked() {
        var uses = AudioSessionUses<Int>()
        #expect(uses.begin(.reading(ducksOthers: true), by: 1) == .activate(readingLow))
        // The same holder again replaces its use (auto read waiting between messages).
        #expect(uses.begin(.reading(ducksOthers: false), by: 1) == .restart(readingMixed))
        #expect(uses.end(by: 1) == .deactivate)
    }

    // MARK: Music lowered under a reply comes back up

    private let duckingOwnSound = AudioSessionPlan(options: [.duckOthers, .defaultToSpeaker, .allowBluetoothA2DP], staysOffAirPlay: true)

    @Test func autoReadLowersMusicForEachMessageAndRestartsTheSessionToRaiseIt() {
        var uses = AudioSessionUses<Int>()
        #expect(uses.begin(.reading(ducksOthers: false), by: 1) == .activate(readingMixed))
        for _ in 1...2 {
            #expect(uses.begin(.reading(ducksOthers: true), by: 1) == .activate(readingLow))
            #expect(uses.begin(.reading(ducksOthers: false), by: 1) == .restart(readingMixed))
            #expect(uses.restartPending)
            uses.restarted()
            // Waiting again: nothing is lowered, so nothing restarts.
            #expect(uses.begin(.reading(ducksOthers: false), by: 1) == .activate(readingMixed))
        }
    }

    @Test func aMessageArrivingBeforeTheRestartKeepsMusicLowered() {
        var uses = AudioSessionUses<Int>()
        _ = uses.begin(.reading(ducksOthers: true), by: 1)
        #expect(uses.begin(.reading(ducksOthers: false), by: 1) == .restart(readingMixed))
        #expect(uses.begin(.reading(ducksOthers: true), by: 1) == .activate(readingLow))
        #expect(!uses.restartPending)
        #expect(uses.begin(.reading(ducksOthers: false), by: 1) == .restart(readingMixed))
    }

    @Test func turningAutoReadOffBeforeTheRestartJustEndsTheSession() {
        var uses = AudioSessionUses<Int>()
        _ = uses.begin(.reading(ducksOthers: true), by: 1)
        _ = uses.begin(.reading(ducksOthers: false), by: 1)
        #expect(uses.end(by: 1) == .deactivate)
        #expect(!uses.restartPending)
    }

    @Test func theSessionNeverRestartsUnderARunningMicrophone() {
        var uses = AudioSessionUses<Int>()
        // A take that lowered music, then auto read holding the session under it.
        #expect(uses.begin(.dictating, by: 2) == .activate(duckingOwnSound))
        #expect(uses.begin(.reading(ducksOthers: false), by: 1) == .activate(mixingOwnSound))
        #expect(!uses.restartPending)
        // The microphone stopped: now it can, and music comes back up.
        #expect(uses.end(by: 2) == .restart(readingMixed))
    }

    @Test func oidoStartingUnderAReplyRaisesMusicBeforeItsMicrophoneOpens() {
        var uses = AudioSessionUses<Int>()
        _ = uses.begin(.reading(ducksOthers: true), by: 1)
        // Later it would have to wait until Oído ends, which can be all day.
        #expect(uses.begin(.listening, by: 2) == .restart(mixingOwnSound))
        uses.restarted()
        #expect(uses.begin(.reading(ducksOthers: true), by: 1) == .activate(mixingOwnSound))
        #expect(uses.begin(.reading(ducksOthers: false), by: 1) == .activate(mixingOwnSound))
    }

    /// A session able to record made YouTube on the same iPhone stop for each message (Manny, Dec
    /// 2026; it hadn't while reading only played, until 26 Nov): it's for when a microphone is used.
    @Test func readingAloudOnlyPlaysUnlessAMicrophoneIsInUse() {
        #expect(AudioSessionPlan.resolve([.reading(ducksOthers: true)]) == readingLow)
        #expect(AudioSessionPlan.resolve([.reading(ducksOthers: false)]) == readingMixed)
        // iOS refuses the speaker and Bluetooth options on a session that only plays.
        #expect(readingMixed.options.isDisjoint(with: [.defaultToSpeaker, .allowBluetoothA2DP]))
        for microphone in [AudioUse.listening, .dictating, .standby] {
            #expect(AudioSessionPlan.resolve([.reading(ducksOthers: false), microphone]) == mixingOwnSound)
        }
    }

    /// Playback follows AirPlay to a TV by itself; play-and-record can be kept on the iPhone. So
    /// when the TV has the sound, replies go back to that, until the session ends or restarts.
    @Test func repliesLeaveATVThatTookThem() {
        var uses = AudioSessionUses<Int>()
        #expect(uses.begin(.reading(ducksOthers: true), by: 1) == .activate(readingLow))
        #expect(uses.playbackReachedTV() == duckingOwnSound)
        #expect(uses.begin(.reading(ducksOthers: true), by: 1) == .activate(duckingOwnSound))
        #expect(uses.begin(.reading(ducksOthers: false), by: 1) == .restart(mixingOwnSound))
        uses.restarted()
        #expect(uses.plan == readingMixed)
        _ = uses.playbackReachedTV()
        #expect(uses.end(by: 1) == .deactivate)
        #expect(uses.begin(.reading(ducksOthers: true), by: 1) == .activate(readingLow))
        // Nothing to move when the session already records.
        _ = uses.begin(.listening, by: 2)
        #expect(uses.playbackReachedTV() == nil)
    }

    @Test func dictatingWhileAutoReadWaitsNeverLeavesMusicLowered() {
        var uses = AudioSessionUses<Int>()
        // Auto read holds the session between messages; iOS raises other audio again only when
        // the session ends. A take lowering music on top of it would leave it lowered for as
        // long as auto read stays on, so the take mixes.
        #expect(uses.begin(.reading(ducksOthers: false), by: 1) == .activate(readingMixed))
        #expect(uses.begin(.dictating, by: 2) == .activate(mixingOwnSound))
        #expect(uses.end(by: 2) == .activate(readingMixed))
        #expect(uses.plan == readingMixed)
    }

    @Test func onlyHappiersOwnSoundIsPulledOffAMirroredTV() {
        // Speaking or dictating: the sound and the microphone come back to the iPhone when a
        // mirrored screen took the route. Oído or the keyboard's standby alone leave it alone.
        #expect(AudioSessionPlan.resolve([.listening])?.staysOffAirPlay == false)
        #expect(AudioSessionPlan.resolve([.standby])?.staysOffAirPlay == false)
        #expect(AudioSessionPlan.resolve([.standby, .dictating])?.staysOffAirPlay == true)
        #expect(AudioSessionPlan.resolve([.listening, .reading(ducksOthers: true)])?.staysOffAirPlay == true)
        #expect(AudioSessionPlan.resolve([.dictating])?.staysOffAirPlay == true)
    }

    // MARK: Microphone recovery

    @Test func comesBackAfterACallEvenWithoutShouldResume() {
        var mic = MicrophoneRecovery()
        #expect(mic.handle(.asked) == .start)
        #expect(mic.phase == .starting)
        #expect(mic.handle(.started) == .none)
        #expect(mic.phase == .running)
        #expect(mic.handle(.interruptionBegan) == .stop)
        #expect(mic.phase == .interrupted)
        // Nothing retries on a timer while the other app holds the microphone.
        #expect(mic.handle(.retryDue) == .none)
        #expect(mic.handle(.interruptionEnded) == .start)
        #expect(mic.handle(.started) == .none)
        #expect(mic.phase == .running)
    }

    @Test func aBusyMicrophoneIsRetriedWithBackoff() {
        var mic = MicrophoneRecovery()
        _ = mic.handle(.asked)
        _ = mic.handle(.started)
        _ = mic.handle(.interruptionBegan)
        _ = mic.handle(.interruptionEnded)
        #expect(mic.handle(.startFailed) == .retry(after: .seconds(1)))
        #expect(mic.phase == .waiting)
        #expect(mic.handle(.retryDue) == .start)
        #expect(mic.handle(.startFailed) == .retry(after: .seconds(2)))
        _ = mic.handle(.retryDue)
        #expect(mic.handle(.startFailed) == .retry(after: .seconds(4)))
        for _ in 0..<6 {
            _ = mic.handle(.retryDue)
            _ = mic.handle(.startFailed)
        }
        _ = mic.handle(.retryDue)
        #expect(mic.handle(.startFailed) == .retry(after: .seconds(30)))
        // Once it runs, the next failure starts the backoff over.
        _ = mic.handle(.retryDue)
        _ = mic.handle(.started)
        _ = mic.handle(.engineStopped)
        #expect(mic.handle(.startFailed) == .retry(after: .seconds(1)))
    }

    @Test func anEngineThatStoppedItselfRestarts() {
        var mic = MicrophoneRecovery()
        _ = mic.handle(.asked)
        _ = mic.handle(.started)
        // AirPods connected: the engine stops itself on the new configuration.
        #expect(mic.handle(.engineStopped) == .start)
        _ = mic.handle(.started)
        // Media services reset: everything is rebuilt.
        #expect(mic.handle(.servicesReset) == .start)
        _ = mic.handle(.started)
        // A route change with the engine still running changes nothing.
        #expect(mic.handle(.routeChanged) == .none)
    }

    @Test func aConfigurationChangeDuringACallWaitsForTheCallToEnd() {
        var mic = MicrophoneRecovery()
        _ = mic.handle(.asked)
        _ = mic.handle(.started)
        _ = mic.handle(.interruptionBegan)
        #expect(mic.handle(.engineStopped) == .none)
        #expect(mic.handle(.routeChanged) == .none)
        #expect(mic.phase == .interrupted)
    }

    @Test func comingBackToTheAppTriesAgain() {
        var mic = MicrophoneRecovery()
        _ = mic.handle(.asked)
        _ = mic.handle(.started)
        _ = mic.handle(.interruptionBegan)
        // The other app never said it was done (no interruption end): opening Happier retries.
        #expect(mic.handle(.becameActive) == .start)
        // Still taken (a call going on): from now on retried on a timer.
        #expect(mic.handle(.startFailed) == .retry(after: .seconds(1)))
        // A new route while waiting (a headset) is worth a try at once.
        #expect(mic.handle(.routeChanged) == .start)
    }

    @Test func dictatingDuringACallTriesOnceWithoutStartingTheTimer() {
        var mic = MicrophoneRecovery()
        _ = mic.handle(.asked)
        _ = mic.handle(.started)
        _ = mic.handle(.interruptionBegan)
        #expect(mic.handle(.asked) == .start)
        #expect(mic.handle(.startFailed) == .none)
        #expect(mic.phase == .interrupted)
        #expect(mic.handle(.interruptionEnded) == .start)
    }

    @Test func nobodyListeningStopsAndIgnoresLaterEvents() {
        var mic = MicrophoneRecovery()
        _ = mic.handle(.asked)
        _ = mic.handle(.started)
        _ = mic.handle(.interruptionBegan)
        #expect(mic.handle(.unwanted) == .stop)
        #expect(mic.phase == .off)
        #expect(mic.handle(.interruptionEnded) == .none)
        #expect(mic.handle(.becameActive) == .none)
        #expect(mic.handle(.engineStopped) == .none)
        #expect(mic.handle(.retryDue) == .none)
        #expect(mic.handle(.unwanted) == .none)
        // A start that failed after everyone left asks for nothing more.
        #expect(mic.handle(.startFailed) == .none)
        #expect(mic.phase == .off)
    }

    @Test func askingWhileRunningChangesNothing() {
        var mic = MicrophoneRecovery()
        _ = mic.handle(.asked)
        _ = mic.handle(.started)
        #expect(mic.handle(.asked) == .none)
        #expect(mic.phase == .running)
    }
}
