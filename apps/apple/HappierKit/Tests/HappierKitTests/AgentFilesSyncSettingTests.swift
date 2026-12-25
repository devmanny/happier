import Foundation
import Testing
@testable import HappierKit

/// Whether the account's computers keep their agents' memory and instruction files the same (`agentFilesSyncEnabled`).
@Suite struct AgentFilesSyncSettingTests {
    @Test func theSyncIsOffUntilTheUserTurnsItOn() {
        var settings = AccountSettings(values: ["other": "kept"])
        #expect(!settings.agentFilesSyncEnabled)
        settings = settings.merging(settings.delta(agentFilesSyncEnabled: true))
        #expect(settings.agentFilesSyncEnabled)
        #expect(settings.values["agentFilesSyncEnabled"] == true)
        #expect(settings.values["other"] == "kept")
        settings = settings.merging(settings.delta(agentFilesSyncEnabled: false))
        #expect(!settings.agentFilesSyncEnabled)
    }

    /// Only computers read those files, so catching up on one must not reload this app's tasks and agents.
    @Test func aSyncedFileMakesTheAppReadNothingAgain() {
        #expect(AccountKVSync.page(["changes": [["cursor": 3, "kind": "kv", "entityId": "agentfile"]], "nextCursor": 3]).refresh == .none)
    }
}
