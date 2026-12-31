import Testing
@testable import HappierKit

/// Auto read goes to sleep by itself in the background once nothing is coming: the agent is done and half an hour
/// went by without a message, so the silent keep-alive and the open socket don't run for hours. It wakes when the
/// app comes back to the foreground.
@Suite struct AutoReadIdleTests {
    private func waiting(working: Bool = false, awakeAnyway: Bool = false) -> AutoReadIdle.State {
        .init(reading: false, waiting: 0, inBackground: true, working: working, awakeAnyway: awakeAnyway)
    }

    /// Manny, 31 Dec 2026: with the app minimized nothing was read until he opened it. It slept after five minutes
    /// without a message, and an agent at work is often silent for longer.
    @Test func itStaysAwakeWhileTheAgentWorks() {
        var idle = AutoReadIdle()
        idle.note(waiting(working: true), at: 0)
        #expect(idle.deadline == nil)
        let slept = idle.sleepIfDue(at: 3 * 3_600)
        #expect(!slept)
        // Done: the count starts then.
        idle.note(waiting(), at: 10_000)
        #expect(idle.deadline == 10_000 + AutoReadIdle.defaultLimit)
    }

    @Test func anAgentThatComesBackOnItsOwnIsStillHeard() {
        // Tests, an upload, another session's answer: a turn that ends to wait for those went on 8 to 27 minutes later.
        var idle = AutoReadIdle()
        idle.note(waiting(), at: 0)
        let early = idle.sleepIfDue(at: 27 * 60)
        #expect(!early)
        let due = idle.sleepIfDue(at: 30 * 60)
        #expect(due && idle.isAsleep)
    }

    @Test func itDoesNotSleepWhenThatSavesNothing() {
        var idle = AutoReadIdle()
        idle.note(waiting(awakeAnyway: true), at: 0)
        #expect(idle.deadline == nil)
        idle.note(waiting(), at: 100)
        #expect(idle.deadline == 100 + AutoReadIdle.defaultLimit)
    }

    @Test func eachNewMessageReadRestartsTheCount() {
        var idle = AutoReadIdle(limit: 300)
        idle.note(waiting(), at: 0)
        // The conversation changes, with nothing new to read.
        idle.note(waiting(), at: 240)
        #expect(idle.deadline == 300)
        // Reading, or messages waiting their turn, isn't idle.
        idle.note(.init(reading: true, waiting: 0, inBackground: true), at: 250)
        #expect(idle.deadline == nil)
        idle.note(.init(reading: false, waiting: 2, inBackground: true), at: 260)
        #expect(idle.deadline == nil)
        idle.note(waiting(), at: 280)
        #expect(idle.deadline == 580)
    }

    @Test func asleepItStaysAsleepUntilTheForegroundWakesIt() {
        var idle = AutoReadIdle(limit: 300)
        idle.note(waiting(), at: 0)
        let slept = idle.sleepIfDue(at: 300)
        #expect(slept)
        idle.note(waiting(), at: 400)
        #expect(idle.isAsleep && idle.deadline == nil)
        idle.note(.init(reading: false, waiting: 0, inBackground: false), at: 500)
        #expect(!idle.isAsleep)
        // Back in the background, the count starts again.
        idle.note(waiting(), at: 1_000)
        #expect(idle.deadline == 1_300)
    }
}
