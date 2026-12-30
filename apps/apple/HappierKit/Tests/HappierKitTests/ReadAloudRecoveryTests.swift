import Testing
@testable import HappierKit

/// A call, Siri or headphones that come and go stop what Happier plays without the voice ever saying it
/// finished: from then on every new message waited behind it, in the background and in front (29 Dec 2026).
@Suite struct ReadAloudRecoveryTests {
    @Test func theVoiceStartsAgainWhenTheCallEnds() {
        var recovery = ReadAloudRecovery()
        #expect(recovery.handle(.interruptionBegan) == .none)
        #expect(recovery.handle(.interruptionEnded) == .restart)
        // Once: an end nobody saw begin has nothing to bring back.
        #expect(recovery.handle(.interruptionEnded) == .none)
    }

    /// iOS doesn't promise an end for every interruption.
    @Test func comingBackToTheAppMakesUpForAnEndThatNeverCame() {
        var recovery = ReadAloudRecovery()
        #expect(recovery.handle(.becameActive) == .none)
        _ = recovery.handle(.interruptionBegan)
        #expect(recovery.handle(.becameActive) == .restart)
        #expect(recovery.handle(.becameActive) == .none)
    }

    @Test func headphonesThatComeOrGoOnlyStopTheSilence() {
        var recovery = ReadAloudRecovery()
        #expect(recovery.handle(.silenceStopped) == .silence)
        // During a call nothing can play yet: its end brings everything back.
        _ = recovery.handle(.interruptionBegan)
        #expect(recovery.handle(.silenceStopped) == .none)
        #expect(recovery.handle(.interruptionEnded) == .restart)
        #expect(recovery.handle(.silenceStopped) == .silence)
    }

    /// Whatever stopped it, and even with an interruption still open: messages are waiting behind it.
    @Test func aVoiceFoundStoppedStartsAgain() {
        var recovery = ReadAloudRecovery()
        #expect(recovery.handle(.voiceFoundStopped) == .restart)
        _ = recovery.handle(.interruptionBegan)
        #expect(recovery.handle(.voiceFoundStopped) == .restart)
        #expect(recovery.handle(.interruptionEnded) == .restart)
    }

    @Test func servicesResetRebuildsEverything() {
        var recovery = ReadAloudRecovery()
        _ = recovery.handle(.interruptionBegan)
        #expect(recovery.handle(.servicesReset) == .restart)
        #expect(recovery.handle(.becameActive) == .none)
    }
}
