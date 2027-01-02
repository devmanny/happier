import Foundation
import Testing
@testable import HappierKit

/// The microphone the keyboard asks for: turned on once Happier is in front, at the first tap.
struct KeyboardMicrophoneStartTests {
    private let tap = Date(timeIntervalSinceReferenceDate: 0)
    private func after(_ seconds: TimeInterval) -> Date { tap.addingTimeInterval(seconds) }

    @Test func itWaitsUntilHappierIsInFront() {
        var start = KeyboardMicrophoneStart()
        let asked = start.asked(at: tap, inFront: false)
        #expect(asked == .wait)
        let front = start.cameToFront(at: after(1.2))
        #expect(front == .start)
    }

    @Test func alreadyInFrontItStartsAtOnce() {
        var start = KeyboardMicrophoneStart()
        let asked = start.asked(at: tap, inFront: true)
        #expect(asked == .start)
    }

    @Test func theLinkAndTheKeyboardsRequestAreOne() {
        // Both arrive, in any order, and coming to the front again changes nothing.
        var start = KeyboardMicrophoneStart()
        _ = start.asked(at: tap, inFront: true)
        let again = start.asked(at: after(0.1), inFront: true)
        #expect(again == .wait)
        let front = start.cameToFront(at: after(0.2))
        #expect(front == .wait)
    }

    @Test func aRefusalIsTriedAgain() {
        var start = KeyboardMicrophoneStart()
        _ = start.asked(at: tap, inFront: true)
        let refused = start.refused(at: after(0.3), inFront: true)
        #expect(refused == .retry(after: 0.5))
        let due = start.retryDue(at: after(0.8), inFront: true)
        #expect(due == .start)
    }

    @Test func refusedOnTheWayItWaitsForTheFront() {
        var start = KeyboardMicrophoneStart()
        _ = start.asked(at: tap, inFront: true)
        let refused = start.refused(at: after(0.3), inFront: false)
        #expect(refused == .wait)
        let front = start.cameToFront(at: after(1))
        #expect(front == .start)
    }

    @Test func itGivesUpInTheEnd() {
        var start = KeyboardMicrophoneStart()
        _ = start.asked(at: tap, inFront: true)
        let refused = start.refused(at: after(KeyboardMicrophoneStart.window + 1), inFront: true)
        #expect(refused == .giveUp)
        let front = start.cameToFront(at: after(KeyboardMicrophoneStart.window + 2))
        #expect(front == .wait)
    }

    @Test func anOldRequestDoesNothing() {
        // Happier opened by hand a while after: nobody is waiting for the microphone any more.
        var start = KeyboardMicrophoneStart()
        _ = start.asked(at: tap, inFront: false)
        let front = start.cameToFront(at: after(60))
        #expect(front == .wait)
    }

    @Test func onceOnNothingIsPending() {
        var start = KeyboardMicrophoneStart()
        _ = start.asked(at: tap, inFront: true)
        start.settled()
        let front = start.cameToFront(at: after(2))
        #expect(front == .wait)
        // It ran out meanwhile, and the keyboard asks again.
        let asked = start.asked(at: after(5), inFront: true)
        #expect(asked == .start)
    }
}
