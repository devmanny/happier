import Testing
@testable import HappierKit

/// A session's bar keeps its title in view: at most three buttons beside it, two when a back
/// button already sits there. Everything else is in the ⓘ menu, which is always there.
struct SessionToolbarLayoutTests {
    @Test func atMostThreeButtonsAndTwoBesideABackButton() {
        let alone = SessionToolbarLayout.slots(hasBackButton: false)
        let withBack = SessionToolbarLayout.slots(hasBackButton: true)
        #expect(alone.count <= 3)
        #expect(withBack.count <= 2)
        #expect(alone.contains(.details) && withBack.contains(.details))
    }

    /// On an iPhone the bar is the title and ⓘ (Manny, Dec 2026); the usage comes out when it's running out.
    @Test func usageShowsBesideABackButtonOnlyWhenItRunsOut() {
        #expect(SessionToolbarLayout.slots(hasBackButton: true) == [.details])
        #expect(SessionToolbarLayout.slots(hasBackButton: true, usage: [0.79, nil]) == [.details])
        #expect(SessionToolbarLayout.slots(hasBackButton: true, usage: [0.2, 0.8]) == [.usage, .details])
        #expect(SessionToolbarLayout.slots(hasBackButton: false, usage: [0.1]).contains(.usage))
    }

    @Test func whatLeavesTheBarIsInTheMenu() {
        for hasBackButton in [false, true] {
            let bar = SessionToolbarLayout.slots(hasBackButton: hasBackButton)
            #expect(SessionToolbarLayout.readAloudInMenu(hasBackButton: hasBackButton) == !bar.contains(.readAloud))
        }
    }
}
