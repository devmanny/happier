import Foundation
import Testing
@testable import HappierKit

/// How the agents' thinking shows, kept in the account settings so every conversation and device agrees.
@Suite struct ThinkingDisplayTests {
    @Test func theThinkingIsOpenUntilTheUserSaysOtherwise() {
        var settings = AccountSettings(values: ["other": "kept"])
        #expect(settings.thinkingDisplay == .open)
        for choice in AccountSettings.ThinkingDisplay.allCases {
            settings = settings.merging(settings.delta(thinkingDisplay: choice))
            #expect(settings.thinkingDisplay == choice)
        }
        #expect(settings.values["other"] == "kept")
        // One a later version writes: in sight, never lost.
        #expect(AccountSettings(values: [AccountSettings.thinkingDisplayKey: "summarized"]).thinkingDisplay == .open)
    }
}
