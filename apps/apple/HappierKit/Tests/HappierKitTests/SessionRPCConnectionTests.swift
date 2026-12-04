import Foundation
import Testing
@testable import HappierKit

/// Coming back to the app (from the share sheet, a notification) the relay connection takes a
/// moment to return. A call made meanwhile, like uploading shared files, waits for it within its
/// own time budget instead of failing at once with "Not connected".
@MainActor
struct SessionRPCConnectionTests {
    @Test func waitsForTheConnectionWithinItsTimeoutBeforeGivingUp() async {
        let store = HappierStore(server: URL(string: "http://127.0.0.1:1")!)
        store.phase = .ready
        let clock = ContinuousClock()
        let started = clock.now
        await #expect(throws: HappierStore.RPCError.self) {
            _ = try await store.sessionRPC("s1", method: "ping", params: [:], timeout: .milliseconds(400))
        }
        #expect(clock.now - started >= .milliseconds(350))
    }

    /// Reading aloud and Oído (sending what the watch heard) each keep the connection open in the
    /// background; one letting go mustn't close it under the other.
    @Test func theConnectionStaysInTheBackgroundUntilEveryHolderLetsGo() {
        let store = HappierStore(server: URL(string: "http://127.0.0.1:1")!)
        #expect(!store.keepsConnectionInBackground)
        store.holdConnectionInBackground("read-aloud")
        store.holdConnectionInBackground("oido-watch")
        store.releaseConnectionInBackground("oido-watch")
        store.releaseConnectionInBackground("oido-watch")
        #expect(store.keepsConnectionInBackground)
        store.releaseConnectionInBackground("read-aloud")
        #expect(!store.keepsConnectionInBackground)
    }

    @Test func signedOutThereIsNothingToWaitFor() async {
        let store = HappierStore(server: URL(string: "http://127.0.0.1:1")!)
        let clock = ContinuousClock()
        let started = clock.now
        await #expect(throws: HappierStore.RPCError.self) {
            _ = try await store.sessionRPC("s1", method: "ping", params: [:], timeout: .seconds(5))
        }
        #expect(clock.now - started < .seconds(1))
    }
}
