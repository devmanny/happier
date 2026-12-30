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

    /// The title's island never reaches the buttons on its sides, down to the narrowest iPhone, and gives
    /// up room when one more button comes out.
    @Test(arguments: [320.0, 375, 402, 440], [1, 2])
    func theTitleFitsBetweenTheButtons(bar: Double, trailing: Int) {
        let title = SessionToolbarLayout.titleWidth(bar: bar, trailingButtons: trailing)
        let buttons = SessionToolbarLayout.buttonSize * Double(1 + trailing)
        #expect(title + buttons + 2 * SessionToolbarLayout.margin + 2 * SessionToolbarLayout.gap <= bar)
        #expect(title >= 120)
        #expect(SessionToolbarLayout.titleWidth(bar: bar, trailingButtons: trailing + 1) < title)
    }

    /// Before the bar has a size there is no room, not a negative one.
    @Test func aBarWithoutSizeHasNoRoom() {
        #expect(SessionToolbarLayout.titleWidth(bar: 0, trailingButtons: 1) == 0)
    }
}
